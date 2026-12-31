// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Who gets a home, and what is written to it before they do.

use std::collections::BTreeMap;
use std::os::unix::fs::MetadataExt as _;
use std::sync::Arc;
use std::time::Duration;

use arca::{FileStanding, LeaseLost, OpenError, SecurityCap};
use prima::{Generation, HomeId, Mark, RestoreId};

use super::*;

const LEASE_MS: u64 = 15_000;
/// How long its holder writes and renews: a second less.
const HELD_MS: u64 = LEASE_MS - 1_000;

/// Nobody asked for the lease in all of `ms`.
fn stood_still(ms: u64) -> LeaseLost {
    LeaseLost::StoodStill {
        held: Duration::from_millis(ms),
    }
}

/// It was asked for in time, and not written in all of `ms`.
fn unrenewed(ms: u64, why: Option<StoreError>) -> LeaseLost {
    LeaseLost::Unrenewed {
        held: Duration::from_millis(ms),
        why,
    }
}

fn open(folder: &Folder, floor: Option<u64>, clock: &Clock) -> Result<Opening, OpenError> {
    let floor = floor.map(|floor| Generation::new(floor).unwrap());
    testkit::opening_in(folder, floor, DOMAINS, clock)
}

/// Every file of the home, but for what SQLite shares between connections,
/// and none of its blobs. That one is not even looked at: closing it would
/// let go of their locks.
pub(crate) fn files(folder: &Folder) -> BTreeMap<String, Vec<u8>> {
    let files = std::fs::read_dir(&**folder).unwrap();
    let files = files.map(|file| file.unwrap());
    let kept = files.filter(|file| file.file_name() != "home.db-shm" && file.path().is_file());
    kept.map(|file| {
        let name = file.file_name().into_string().unwrap();
        (name, std::fs::read(file.path()).unwrap())
    })
    .collect()
}

async fn count(store: &Store) -> Result<Option<Num>, StoreError> {
    let athanor = ids().0;
    let read = store.read(move |tx| tx.athanor(&testkit::athanor(tx, athanor)).one(COUNT, ()));
    read.await
}

async fn note(store: &Store, seq: i64) -> Result<(), StoreError> {
    let athanor = ids().0;
    let done = store.write(Lane::Normal, move |tx| {
        add(&tx.athanor(&testkit::athanor(tx, athanor)), seq, "a note")
    });
    done.await
}

/// Holds up the writer until what is answered first is dropped. It is at it
/// by the time this answers.
async fn held_up(
    store: &Store,
) -> (
    std::sync::mpsc::Sender<()>,
    tokio::task::JoinHandle<Result<(), StoreError>>,
) {
    let (free, held) = std::sync::mpsc::channel();
    let (at_work, working) = tokio::sync::oneshot::channel();
    let store = store.clone();
    let stuck = tokio::spawn(async move {
        let stuck = store.write(Lane::Normal, move |_| {
            at_work.send(()).unwrap();
            // An error is that it is let go.
            let _ = held.recv();
            Ok::<_, StoreError>(())
        });
        stuck.await
    });
    working.await.unwrap();
    (free, stuck)
}

#[tokio::test]
async fn every_opening_goes_on_from_the_last() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let first = open(&folder, None, &clock).unwrap();
    assert_eq!(first.standing, FileStanding::Fresh);
    assert_eq!(first.store.generation(), Generation::FIRST);
    note(&first.store, 1).await.unwrap();
    // Someone else's file is not opened, and neither is this one twice.
    assert_eq!(open(&folder, None, &clock).err(), Some(OpenError::Held));
    let home = first.store.home();
    first.lease.release().await.unwrap();
    assert_eq!(note(&first.store, 2).await, Err(StoreError::NotOwner));
    assert_eq!(count(&first.store).await, Err(StoreError::NotOwner));
    // All it wrote is in the one file.
    let left: Vec<_> = files(&folder).into_keys().collect();
    assert_eq!(left, ["home.db", "lock", "reserve"]);

    let second = open(&folder, Some(1), &clock).unwrap();
    assert_eq!(second.standing, FileStanding::Continued);
    assert_eq!(second.store.generation().get(), 2);
    assert_eq!(second.store.home(), home);
    assert_eq!(count(&second.store).await, Ok(Some(Num(1))));
    second.lease.release().await.unwrap();
    // One whose floor is past the file's was served elsewhere since.
    testkit::by_hand(&folder, "UPDATE leases SET generation = 9");
    let third = open(&folder, Some(4), &clock).unwrap();
    assert_eq!(third.store.generation().get(), 10);
}

#[tokio::test]
async fn a_file_older_than_one_served_is_refused_with_nothing_written() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let first = open(&folder, None, &clock).unwrap();
    note(&first.store, 1).await.unwrap();
    first.lease.release().await.unwrap();
    let before = files(&folder);
    let refused = Err(OpenError::RolledBack {
        row: Some(Mark::of(Generation::FIRST)),
        floor: Mark::of(Generation::new(2).unwrap()),
    });
    // Asked again, it is as old as it was.
    for _ in 0..2 {
        assert_eq!(open(&folder, Some(2), &clock).map(drop), refused);
        assert_eq!(files(&folder), before);
    }
    // One that says it was put back opens past both.
    let restore = RestoreId::mint(1, [4; 10]);
    let declare = format!("UPDATE server_meta SET restore_marker = '{restore}'");
    testkit::by_hand(&folder, &declare);
    let restored = open(&folder, Some(2), &clock).unwrap();
    assert_eq!(restored.standing, FileStanding::RestoreDeclared(restore));
    assert_eq!(restored.store.generation().get(), 3);
    restored.lease.release().await.unwrap();
    // Until it is taken away, it says so still.
    let again = open(&folder, Some(3), &clock).unwrap();
    assert_eq!(again.standing, FileStanding::RestoreDeclared(restore));
}

/// What `store` commits that takes authority away, and how far the home comes
/// with it.
async fn reduce(store: &Store, cap: &Arc<SecurityCap>) -> Mark {
    let cap = cap.clone();
    let reduced = store.write(Lane::Control, move |tx| tx.security(&cap).reduces());
    let mark = reduced
        .await
        .unwrap()
        .expect("it is the first of its transaction");
    assert_eq!(store.mark().await, Ok(mark));
    mark
}

/// The home of a folder, put in the place of whatever is there: its file as it
/// was at one moment, with the journal it had then.
fn put_back(folder: &Folder, was: &BTreeMap<String, Vec<u8>>) {
    for name in files(folder).keys() {
        std::fs::remove_file(folder.join(name)).unwrap();
    }
    let _ = std::fs::remove_file(folder.join("home.db-shm"));
    for (name, bytes) in was {
        written(&folder.join(name), bytes);
    }
}

/// Ends `opening` without a word, as a kill does: its lease and its journal
/// stay as they are.
async fn killed(opening: Opening, folder: &Folder) {
    let was = files(folder);
    let closed = testkit::closed(&opening.store);
    drop(opening);
    closed.await;
    put_back(folder, &was);
}

/// One transaction is one reduction, however often it says so, and one that
/// comes to nothing is none.
#[tokio::test]
async fn a_reduction_is_counted_once_in_the_commit_that_makes_it() {
    let clock = testkit::clock();
    let opening = home(&clock).await;
    let (store, cap) = (opening.store.clone(), Arc::new(opening.cap));
    let at = |authority_rev| Mark {
        generation: Generation::FIRST,
        authority_rev,
    };
    assert_eq!(store.mark().await, Ok(at(0)));
    let reduces = |says: Result<(), StoreError>| {
        let cap = cap.clone();
        store.write(Lane::Control, move |tx| {
            let security = tx.security(&cap);
            let counted = [security.reduces()?, tx.security(&cap).reduces()?];
            says.map(|()| counted)
        })
    };
    let undone = Err(StoreError::Unavailable);
    assert_eq!(reduces(undone.clone()).await, undone.map(|()| [None; 2]));
    assert_eq!(store.mark().await, Ok(at(0)));
    assert_eq!(reduces(Ok(())).await, Ok([Some(at(1)), None]));
    assert_eq!(reduces(Ok(())).await, Ok([Some(at(2)), None]));
    // One that takes nothing away is not among them.
    let other = store.write(Lane::Control, |_| Ok::<_, StoreError>(()));
    assert_eq!(other.await, Ok(()));
    assert_eq!(store.mark().await, Ok(at(2)));
}

/// A file of the last opening itself is an old one where it is of before a
/// reduction that somebody outside it was told of, and is refused as often as
/// it is asked, with nothing written. One that nobody was told of is not seen.
#[tokio::test]
async fn a_file_of_before_a_reduction_that_was_told_is_refused_with_nothing_written() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let first = admitted(open(&folder, None, &clock).unwrap()).await;
    let cap = Arc::new(first.cap);
    let told = reduce(&first.store, &cap).await;
    // All of it is in the journal, and none was folded.
    let old = files(&folder);
    let last = reduce(&first.store, &cap).await;
    assert_eq!((told.authority_rev, last.authority_rev), (1, 2));
    let (store, lease) = (first.store, first.lease);
    lease.release().await.unwrap();
    testkit::closed(&store).await;
    drop(store);
    let whole = files(&folder);

    put_back(&folder, &old);
    let past = |floor| testkit::opening_past(&folder, Some(floor), DOMAINS, &clock);
    for _ in 0..2 {
        let refused = OpenError::RolledBack {
            row: Some(told),
            floor: last,
        };
        assert_eq!(past(last).err(), Some(refused));
        assert_eq!(files(&folder), old);
    }
    // Nobody was told of the last one: the file is as far as is known.
    let unseen = past(told).unwrap();
    assert_eq!(unseen.store.mark().await.unwrap().authority_rev, 1);
    assert_eq!(unseen.store.generation().get(), 2);
    killed(unseen, &folder).await;

    // The file that has both opens, whatever was told of them.
    for floor in [told, last] {
        put_back(&folder, &whole);
        let next = past(floor).unwrap();
        let mark = next.store.mark().await.unwrap();
        assert_eq!((mark.generation.get(), mark.authority_rev), (2, 2));
        killed(next, &folder).await;
    }
}

/// A restore that is declared comes past both numbers, whichever was the
/// greater, and what was there before it is an old file from then on.
#[tokio::test]
async fn a_declared_restore_comes_past_every_reduction_that_was_told() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let first = admitted(open(&folder, None, &clock).unwrap()).await;
    first.lease.release().await.unwrap();
    testkit::closed(&first.store).await;
    let snapshot = files(&folder);
    let declared = testkit::declare_restore_in(&folder, DOMAINS, &clock).unwrap();
    let floor = Mark {
        generation: Generation::new(6).unwrap(),
        authority_rev: 9,
    };
    let past = |floor| testkit::opening_past(&folder, Some(floor), DOMAINS, &clock);
    let restored = past(floor).unwrap();
    assert_eq!(restored.standing, FileStanding::RestoreDeclared(declared));
    // Until it is taken away nothing is, and the restore stands.
    let before = restored.store.mark().await.unwrap();
    assert_eq!((before.generation.get(), before.authority_rev), (7, 0));
    let cap = restored.cap;
    let uncounted = Arc::new(cap);
    let cap = uncounted.clone();
    let refused = restored.store.write(Lane::Control, move |tx| {
        tx.security(&uncounted).restored(declared)
    });
    assert_eq!(refused.await, Err(StoreError::Internal));
    let done = restored.store.write(Lane::Control, move |tx| {
        let mark = tx.security(&cap).reduces()?;
        tx.security(&cap).restored(declared)?;
        Ok::<_, StoreError>(mark)
    });
    let after = done.await.unwrap().unwrap();
    assert_eq!((after.generation.get(), after.authority_rev), (7, 10));
    restored.lease.release().await.unwrap();
    testkit::closed(&restored.store).await;

    // As it was put back, without saying so.
    let whole = files(&folder);
    put_back(&folder, &snapshot);
    assert!(matches!(past(after), Err(OpenError::RolledBack { .. })));
    assert_eq!(files(&folder), snapshot);
    put_back(&folder, &whole);
    assert_eq!(past(after).unwrap().store.generation().get(), 8);
}

/// Whoever has a home aside takes authority away in it and counts nothing: a
/// number that rose there could hide that the file is old.
#[tokio::test]
async fn a_home_that_is_had_aside_counts_no_reduction() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let first = open(&folder, None, &clock).unwrap();
    first.lease.release().await.unwrap();
    let aside = testkit::opening_aside(&folder, DOMAINS, &clock).unwrap();
    let cap = aside.cap;
    let reduced = aside
        .store
        .write(Lane::Control, move |tx| tx.security(&cap).reduces());
    assert_eq!(reduced.await, Ok(None));
    aside.lease.release().await.unwrap();
    let next = open(&folder, Some(1), &clock).unwrap();
    assert_eq!(next.store.mark().await.unwrap().authority_rev, 0);
}

/// The journal of a home that was cut off holds commits its file does not
/// yet. Closing it would fold them in.
#[tokio::test]
async fn a_refusal_leaves_the_journal_of_a_home_that_was_cut_off() {
    let (folder, copy, clock) = (Folder::new(), Folder::new(), testkit::clock());
    let first = open(&folder, None, &clock).unwrap();
    note(&first.store, 1).await.unwrap();
    made(&copy);
    for (name, bytes) in files(&folder) {
        written(&copy.join(name), bytes);
    }
    let before = files(&copy);
    assert!(!before["home.db-wal"].is_empty());
    assert!(matches!(
        open(&copy, Some(2), &clock),
        Err(OpenError::RolledBack { .. })
    ));
    assert_eq!(files(&copy), before);
    // Its holder's process is gone, so the home is free at once, and has
    // every commit.
    let next = open(&copy, Some(1), &clock).unwrap();
    assert_eq!(next.store.generation().get(), 2);
    assert_eq!(count(&next.store).await, Ok(Some(Num(1))));
}

#[tokio::test]
async fn a_home_that_was_served_and_is_not_there_is_not_made_again() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    assert!(matches!(
        open(&folder, Some(3), &clock),
        Err(OpenError::RolledBack { .. })
    ));
    assert!(!folder.join("home.db").exists());
}

/// The first opening is alive all along, and only slow.
#[tokio::test]
async fn one_that_lost_the_home_cannot_commit_whatever_it_had_begun() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let mut stale = open(&folder, None, &clock).unwrap();
    note(&stale.store, 1).await.unwrap();
    clock.pass_ms(HELD_MS - 1);
    note(&stale.store, 2).await.unwrap();

    // Its own time is over a second before anyone else's begins.
    clock.pass_ms(1);
    assert_eq!(note(&stale.store, 3).await, Err(StoreError::NotOwner));
    assert_eq!(count(&stale.store).await, Err(StoreError::NotOwner));
    clock.pass_ms(LEASE_MS - HELD_MS - 1);
    assert_eq!(open(&folder, None, &clock).err(), Some(OpenError::Held));
    clock.pass_ms(1);
    let mut next = open(&folder, None, &clock).unwrap();
    assert_eq!(next.store.generation().get(), 2);
    let ran = std::sync::Arc::new(AtomicU64::new(0));
    let runs = ran.clone();
    let late = stale.store.write(Lane::Control, move |_| {
        runs.fetch_add(1, Ordering::Relaxed);
        Ok::<_, StoreError>(())
    });
    assert_eq!(late.await, Err(StoreError::NotOwner));
    // It is not even begun.
    assert_eq!(ran.load(Ordering::Relaxed), 0);
    assert_eq!(count(&stale.store).await, Err(StoreError::NotOwner));
    assert_eq!(stale.lease.renew().await, Err(stood_still(LEASE_MS)));
    assert_eq!(stale.lease.release().await, Err(stood_still(LEASE_MS)));

    // And the one that has it goes on.
    note(&next.store, 3).await.unwrap();
    next.lease.renew().await.unwrap();
    assert_eq!(count(&next.store).await, Ok(Some(Num(3))));
    next.lease.release().await.unwrap();
}

/// One writes over and over while another takes the home. What was kept was
/// kept before that, and all of it is there.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn of_two_openings_that_race_only_the_later_one_writes() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let stale = open(&folder, None, &clock).unwrap();
    let writing = stale.store.clone();
    let taken = std::sync::Arc::new(AtomicU64::new(0));
    let is_taken = taken.clone();
    let writer = tokio::spawn(async move {
        let mut kept = 0;
        loop {
            let after = is_taken.load(Ordering::SeqCst) > 0;
            match note(&writing, kept).await {
                Ok(()) if after => return (kept, None),
                Ok(()) => kept += 1,
                Err(why) => return (kept, Some(why)),
            }
        }
    });
    let first = async { while count(&stale.store).await.unwrap() == Some(Num(0)) {} };
    soon(first).await;
    clock.pass_ms(LEASE_MS);
    let next = open(&folder, None, &clock).unwrap();
    taken.store(1, Ordering::SeqCst);
    let at_opening = count(&next.store).await.unwrap().unwrap();
    let (kept, why) = soon(writer).await.unwrap();
    assert_eq!(why, Some(StoreError::NotOwner));
    assert_eq!(at_opening, Num(kept));
    assert_eq!(count(&next.store).await, Ok(Some(at_opening)));
}

#[tokio::test]
async fn a_lease_is_renewed_until_the_time_to_take_it_for_lost_and_never_after() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let mut opening = open(&folder, None, &clock).unwrap();
    for _ in 0..5 {
        clock.pass_ms(HELD_MS - 1);
        opening.lease.renew().await.unwrap();
    }
    note(&opening.store, 1).await.unwrap();
    // Nobody else can have it yet, and it is lost all the same.
    clock.pass_ms(HELD_MS);
    assert_eq!(opening.lease.renew().await, Err(stood_still(HELD_MS)));
    assert_eq!(opening.lease.renew().await, Err(stood_still(HELD_MS)));
    assert_eq!(note(&opening.store, 2).await, Err(StoreError::NotOwner));
    assert_eq!(open(&folder, None, &clock).err(), Some(OpenError::Held));
}

/// As where the file was put back under it, or another machine took the home.
#[tokio::test]
async fn one_whose_file_is_another_openings_is_told_so() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let mut opening = open(&folder, None, &clock).unwrap();
    testkit::by_hand(&folder, "UPDATE leases SET generation = 9");
    assert_eq!(opening.lease.renew().await, Err(LeaseLost::Taken));
}

/// A transaction that does not return holds up the renewal behind it, and
/// not whoever waits for that.
#[tokio::test]
async fn a_lease_is_lost_in_time_though_the_writer_is_stuck() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let mut opening = open(&folder, None, &clock).unwrap();
    let (free, stuck) = held_up(&opening.store).await;
    let passes = async {
        // It waits by now, within its time.
        tokio::task::yield_now().await;
        clock.pass_ms(HELD_MS);
    };
    let (renewed, ()) = soon(async { tokio::join!(opening.lease.renew(), passes) }).await;
    assert_eq!(renewed, Err(unrenewed(HELD_MS, None)));
    drop(free);
    // It had begun in time and ends too late, though nobody else can have had
    // the home since.
    assert_eq!(stuck.await.unwrap(), Err(StoreError::NotOwner));
    // The renewal that was still waiting renews nothing.
    assert_eq!(note(&opening.store, 1).await, Err(StoreError::NotOwner));
}

/// One that is let go of did not stand still for as long as it waited.
#[tokio::test]
async fn a_release_that_was_asked_for_in_time_waited_and_did_not_stand_still() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let opening = open(&folder, None, &clock).unwrap();
    let (free, stuck) = held_up(&opening.store).await;
    let mut releasing = Box::pin(opening.lease.release());
    let asked =
        std::future::poll_fn(|cx| std::task::Poll::Ready(releasing.as_mut().poll(cx).is_pending()));
    assert!(asked.await);
    clock.pass_ms(HELD_MS);
    drop(free);
    assert_eq!(soon(releasing).await, Err(unrenewed(HELD_MS, None)));
    assert_eq!(stuck.await.unwrap(), Err(StoreError::NotOwner));
}

/// Nor was it given up, where its file cannot be written as it is let go of.
#[tokio::test]
async fn a_release_that_cannot_be_written_says_so_and_nothing_of_the_lease() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let opening = open(&folder, None, &clock).unwrap();
    let in_the_way = rusqlite::Connection::open(folder.join("home.db")).unwrap();
    in_the_way.execute_batch("BEGIN IMMEDIATE").unwrap();
    clock.pass_ms(3_000);
    let why = StoreError::Unavailable;
    assert_eq!(
        soon(opening.lease.release()).await,
        Err(LeaseLost::Unreleased { why })
    );
}

/// A renewal is good for as long as it says, and not from when its answer
/// is read.
#[tokio::test]
async fn a_renewal_that_is_collected_too_late_is_none() {
    for (passes, renewed) in [
        (0, Ok(())),
        (HELD_MS - 1, Ok(())),
        (HELD_MS, Err(stood_still(HELD_MS))),
        (LEASE_MS + 1, Err(stood_still(LEASE_MS + 1))),
    ] {
        let (folder, clock) = (Folder::new(), testkit::clock());
        let mut opening = open(&folder, None, &clock).unwrap();
        let store = opening.store.clone();
        let (free, stuck) = held_up(&store).await;
        let mut renewing = Box::pin(opening.lease.renew());
        // It is asked for by now, and cannot be answered yet.
        let asked = std::future::poll_fn(|cx| {
            std::task::Poll::Ready(renewing.as_mut().poll(cx).is_pending())
        });
        assert!(asked.await);
        drop(free);
        stuck.await.unwrap().unwrap();
        // This is done after it, so it was written by now.
        note(&store, 1).await.unwrap();
        clock.pass_ms(passes);
        assert_eq!(renewing.await, renewed, "after {passes} ms");
        let still = renewed.map_err(|_| StoreError::NotOwner);
        assert_eq!(note(&store, 2).await, still, "after {passes} ms");
    }
}

/// Near its end, whoever waits for a renewal looks at the clock as soon as
/// that is over. A busy machine may hold up one look, and not every one.
#[tokio::test]
async fn a_lost_lease_is_told_of_as_its_time_ends() {
    use std::time::{Duration, Instant};
    const LEFT_MS: u64 = 20;
    let mut told = Vec::new();
    for _ in 0..5 {
        let (folder, clock) = (Folder::new(), testkit::clock());
        let mut opening = open(&folder, None, &clock).unwrap();
        clock.pass_ms(HELD_MS - LEFT_MS);
        let (free, stuck) = held_up(&opening.store).await;
        let ends = async {
            tokio::time::sleep(Duration::from_millis(LEFT_MS)).await;
            clock.pass_ms(LEFT_MS);
            Instant::now()
        };
        let renews = async { (opening.lease.renew().await, Instant::now()) };
        let ((renewed, at), over) = soon(async { tokio::join!(renews, ends) }).await;
        drop(free);
        // What it held up ends too late to be kept.
        assert_eq!(stuck.await.unwrap(), Err(StoreError::NotOwner));
        assert_eq!(renewed, Err(unrenewed(HELD_MS, None)));
        told.push(at.duration_since(over));
        if told.iter().any(|late| *late < Duration::from_millis(120)) {
            return;
        }
    }
    panic!("each was told of late: {told:?}");
}

/// A renewal that cannot be written is tried again, and not for ever.
#[tokio::test]
async fn a_lease_is_lost_in_time_though_the_file_cannot_be_written() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let mut opening = open(&folder, None, &clock).unwrap();
    let in_the_way = rusqlite::Connection::open(folder.join("home.db")).unwrap();
    in_the_way.execute_batch("BEGIN IMMEDIATE").unwrap();
    let store = opening.store.clone();
    // The writer does one thing after the other, and a renewal before all
    // else: a write that was asked for after it is answered after it.
    let has_failed = async || {
        tokio::task::yield_now().await;
        assert_eq!(note(&store, 1).await, Err(StoreError::Unavailable));
    };
    // For a while, and it is renewed in the end.
    let goes = async {
        has_failed().await;
        in_the_way.execute_batch("ROLLBACK").unwrap();
    };
    let (renewed, ()) = soon(async { tokio::join!(opening.lease.renew(), goes) }).await;
    assert_eq!(renewed, Ok(()));
    // For longer than the lease has.
    in_the_way.execute_batch("BEGIN IMMEDIATE").unwrap();
    let passes = async {
        has_failed().await;
        clock.pass_ms(HELD_MS);
    };
    let (renewed, ()) = soon(async { tokio::join!(opening.lease.renew(), passes) }).await;
    assert_eq!(
        renewed,
        Err(unrenewed(HELD_MS, Some(StoreError::Unavailable)))
    );
}

/// Whoever writes just now keeps every other from beginning. One that lost the
/// home is told that, and one that has it that it could not be written.
#[tokio::test]
async fn one_that_lost_the_home_is_told_so_though_the_file_is_busy() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let stale = open(&folder, None, &clock).unwrap();
    note(&stale.store, 1).await.unwrap();
    let in_the_way = rusqlite::Connection::open(folder.join("home.db")).unwrap();
    let busy = |then: &str| in_the_way.execute_batch(then).unwrap();
    busy("BEGIN IMMEDIATE");
    assert_eq!(note(&stale.store, 2).await, Err(StoreError::Unavailable));
    // Its time is up, and nobody has the home yet.
    clock.pass_ms(LEASE_MS);
    assert_eq!(note(&stale.store, 2).await, Err(StoreError::NotOwner));
    busy("ROLLBACK");
    let next = open(&folder, None, &clock).unwrap();
    busy("BEGIN IMMEDIATE");
    assert_eq!(note(&stale.store, 2).await, Err(StoreError::NotOwner));
    assert_eq!(note(&next.store, 2).await, Err(StoreError::Unavailable));
    busy("ROLLBACK");
    note(&next.store, 2).await.unwrap();
}

/// The lock is the last holder's from the commit that gave it the home, so
/// that a third takes no living one for dead: neither before that one renews
/// for the first time nor after, and whether the stale one is gone or not.
#[tokio::test]
async fn one_that_took_over_is_not_taken_for_dead_by_a_third() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let stale = open(&folder, None, &clock).unwrap();
    clock.pass_ms(LEASE_MS);
    let mut next = open(&folder, None, &clock).unwrap();
    assert_eq!(next.store.generation().get(), 2);
    // The stale one has the lock it had, which is the home's no more.
    assert_eq!(open(&folder, None, &clock).err(), Some(OpenError::Held));
    assert_eq!(stale.lease.release().await, Err(stood_still(LEASE_MS)));
    assert_eq!(open(&folder, None, &clock).err(), Some(OpenError::Held));
    note(&next.store, 1).await.unwrap();
    next.lease.renew().await.unwrap();
    assert_eq!(open(&folder, None, &clock).err(), Some(OpenError::Held));
    note(&next.store, 2).await.unwrap();
    // It is let go of as its process ends, however long it had the home for:
    // here, with every handle to it.
    let Opening { store, lease, .. } = next;
    drop((store, lease));
    let third = soon(async {
        loop {
            match open(&folder, None, &clock) {
                Ok(third) => break third,
                Err(why) => assert_eq!(why, OpenError::Held),
            }
            tokio::task::yield_now().await;
        }
    });
    let third = third.await;
    assert_eq!(third.store.generation().get(), 3);
    assert_eq!(count(&third.store).await, Ok(Some(Num(2))));
    assert!(!folder.join("lock.part").exists());
}

/// What ends once the home is taken for lost is kept by nobody and told to
/// nobody, though it began in time and whatever it says itself.
#[tokio::test]
async fn a_transaction_that_ends_after_its_lease_comes_to_nothing() {
    const HEAD: Head = Head::new("note.late");
    for (passes, kept) in [(HELD_MS - 1, true), (HELD_MS, false), (LEASE_MS + 1, false)] {
        for on_disk in [true, false] {
            let (folder, clock) = (Folder::new(), testkit::clock());
            let store = if on_disk {
                open(&folder, None, &clock).unwrap().store
            } else {
                testkit::opening_with_domains(&clock, DOMAINS).store
            };
            let lost = |kept| {
                if kept {
                    Ok(())
                } else {
                    Err(StoreError::NotOwner)
                }
            };
            let told = std::sync::Arc::new(AtomicU64::new(0));
            let heard = store.signal(HEAD);
            let (tells, moves) = (told.clone(), clock.clone());
            let written = store.write(Lane::Normal, move |tx| {
                tx.after_commit(move || {
                    tells.fetch_add(1, Ordering::SeqCst);
                });
                let grant = testkit::athanor(tx, ids().0);
                tx.athanor(&grant).signal(HEAD);
                add(&tx.athanor(&grant), 1, "late")?;
                moves.pass_ms(passes);
                Ok::<_, StoreError>(())
            });
            assert_eq!(written.await, lost(kept), "after {passes} ms");
            let found = (told.load(Ordering::SeqCst), *heard.borrow());
            assert_eq!(found, (u64::from(kept), u64::from(kept)));
            if !on_disk {
                continue;
            }
            // The next one finds nothing of it, and reads by the same rule.
            clock.pass_ms(LEASE_MS);
            let next = open(&folder, None, &clock).unwrap();
            assert_eq!(count(&next.store).await, Ok(Some(Num(i64::from(kept)))));
            let moves = clock.clone();
            let read = next.store.read(move |tx| {
                let grant = testkit::athanor(tx, ids().0);
                let _: Option<Num> = tx.athanor(&grant).one(COUNT, ())?;
                moves.pass_ms(passes);
                Ok::<_, StoreError>(())
            });
            assert_eq!(read.await, lost(kept), "after {passes} ms");
        }
    }
}

#[tokio::test]
async fn a_file_with_a_migration_this_release_does_not_know_is_refused() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let first = open(&folder, None, &clock).unwrap();
    first.lease.release().await.unwrap();
    let whole = files(&folder);
    let named = |domain: &str, name: &str| (domain.to_owned(), name.to_owned());
    let unknown = |domain: &str, number: &str| {
        let (domain, name) = named(domain, number);
        Some(OpenError::UnknownMigration { domain, name })
    };
    let another = |domain: &str, number: &str| {
        let (domain, name) = named(domain, number);
        Some(OpenError::ChangedMigration { domain, name })
    };
    let added = "INSERT INTO migrations VALUES ('note_', 3, 'sha256:00', '9.9.9', 1)";
    let changed = "UPDATE migrations SET digest = 'sha256:00' \
                   WHERE domain = 'note_' AND number = 2";
    let gone = "UPDATE migrations SET domain = 'gone_' WHERE domain = 'note_' AND number = 2";
    let own = "INSERT INTO migrations VALUES ('arca_', 9, 'sha256:00', '9.9.9', 1)";
    for (sql, refused) in [
        (added, unknown("note_", "0003")),
        (changed, another("note_", "0002")),
        (gone, unknown("gone_", "0002")),
        (own, unknown("arca_", "0009")),
    ] {
        std::fs::write(folder.join("home.db"), &whole["home.db"]).unwrap();
        testkit::by_hand(&folder, sql);
        let before = files(&folder);
        assert_eq!(open(&folder, None, &clock).err(), refused, "{sql}");
        assert_eq!(files(&folder), before, "{sql}");
    }
}

/// A release that adds a migration and an index brings an older file to
/// it, and the rows that were there with it.
#[tokio::test]
async fn an_older_file_is_brought_to_this_release() {
    const BEFORE: DomainSpec = DomainSpec {
        migrations: match NOTES.migrations {
            [first, ..] => std::slice::from_ref(first),
            [] => &[],
        },
        search: &[],
        statements: &[],
        ..NOTES
    };
    let (folder, clock) = (Folder::new(), testkit::clock());
    let old = testkit::opening_in(&folder, None, &[PEOPLE, BEFORE], &clock).unwrap();
    old.lease.release().await.unwrap();
    let (athanor, _, _) = ids();
    testkit::by_hand(
        &folder,
        &format!(
            "INSERT INTO sanctum_athanors VALUES ('{athanor}');
             INSERT INTO note_items VALUES ('{athanor}', 1, NULL, 'an old kite', NULL, NULL);
             INSERT INTO note_books VALUES ('{athanor}', 1, 'BOOK');"
        ),
    );
    let new = open(&folder, None, &clock).unwrap();
    let read = new.store.read(move |tx| {
        let grant = testkit::athanor(tx, athanor);
        let mine = tx.athanor(&grant);
        let words = [("words", Value::Text("kite"))];
        Ok::<_, StoreError>((mine.many(FIND, words)?, mine.many(BOOKS, ())?))
    });
    assert_eq!(read.await, Ok((vec![Num(1)], vec![Num(1)])));
    new.lease.release().await.unwrap();
    // One that no longer has the index lets go of it.
    let without = [
        PEOPLE,
        DomainSpec {
            search: &[],
            statements: &[],
            ..NOTES
        },
    ];
    let later = testkit::opening_in(&folder, None, &without, &clock).unwrap();
    note_by_hand(&later.store).await;
}

/// What a release does to text that an index already has: it rewrites the
/// rows, gives the column another name and drops one more.
#[tokio::test]
async fn a_migration_changes_a_table_that_has_an_index() {
    const ROWS: &[Table] = &[Table {
        name: "sheet_rows",
        scope: TableScope::Either,
    }];
    const FIRST: Migration = Migration {
        name: "0001_rows",
        sql: "CREATE TABLE sheet_rows (scope_id TEXT NOT NULL, n INTEGER NOT NULL, \
              title TEXT NOT NULL, old TEXT, PRIMARY KEY (scope_id, n)) STRICT",
    };
    const SECOND: Migration = Migration {
        name: "0002_title",
        sql: "UPDATE sheet_rows SET title = 'plain ' || lower(title); \
              DELETE FROM sheet_rows WHERE n = 2; \
              INSERT INTO sheet_rows VALUES ('ath_x', 3, 'added', NULL); \
              ALTER TABLE sheet_rows RENAME COLUMN title TO name; \
              ALTER TABLE sheet_rows DROP COLUMN old",
    };
    enum Sheets {}
    impl Domain for Sheets {
        const PREFIX: &'static str = "sheet_";
        const AFTER: &'static [&'static str] = &[];
        const MIGRATIONS: &'static [Migration] = &[FIRST, SECOND];
        const TABLES: &'static [Table] = ROWS;
        const SEARCH: &'static [arca::SearchIndex] = &[arca::SearchIndex {
            name: "sheet_fts",
            table: "sheet_rows",
            column: "name",
        }];
    }
    arca::statements! { Sheets;
        LOOK = search sheet_fts for ":words" in "own_sheet_rows r" limit 5;
        PUT = insert sheet_rows (n, name);
    }
    const NOW: DomainSpec = DomainSpec::of::<Sheets>();
    const BEFORE: DomainSpec = DomainSpec {
        migrations: &[FIRST],
        search: &[arca::SearchIndex {
            column: "title",
            ..NOW.search[0]
        }],
        statements: &[],
        ..NOW
    };
    let (folder, clock) = (Folder::new(), testkit::clock());
    let old = testkit::opening_in(&folder, None, &[BEFORE], &clock).unwrap();
    old.lease.release().await.unwrap();
    let mine = ids().0;
    testkit::by_hand(
        &folder,
        &format!(
            "INSERT INTO sheet_rows VALUES ('{mine}', 1, 'RED Kite', 'x'), ('{mine}', 2, 'gone', 'x')"
        ),
    );
    let new = testkit::opening_in(&folder, None, &[NOW], &clock).unwrap();
    let done = new.store.write(Lane::Normal, move |tx| {
        let grant = testkit::athanor(tx, mine);
        let rows = tx.athanor(&grant);
        let found = |words| {
            let found = rows.many::<Sheets, N>(LOOK, [("words", Value::Text(words))])?;
            Ok::<_, StoreError>(found.into_iter().map(|N(n)| n).collect::<Vec<_>>())
        };
        // As the row is now, and not as it was.
        assert_eq!(found("plain AND kite")?, [1]);
        assert_eq!(found("gone")?, [0i64; 0]);
        // And the index follows its table again.
        rows.run(
            PUT,
            [("n", Value::Integer(4)), ("name", Value::Text("a kite"))],
        )?;
        assert_eq!(found("kite")?.len(), 2);
        Ok::<_, StoreError>(())
    });
    done.await.unwrap();

    struct N(i64);
    impl Record for N {
        fn read(row: &Row<'_>) -> Result<Self, StoreError> {
            row.integer("n").map(Self)
        }
    }
}

/// SQLite keeps no number past an `i64`. Kept as another it would be a
/// generation that was served, or a fence that was used.
#[tokio::test]
async fn a_lease_whose_numbers_are_spent_is_not_taken() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let first = open(&folder, None, &clock).unwrap();
    first.lease.release().await.unwrap();
    for (column, why) in [
        (
            "generation",
            StoreError::Corrupt {
                statement: "leases",
            },
        ),
        ("fence", StoreError::Internal),
    ] {
        testkit::by_hand(&folder, "UPDATE leases SET generation = 1, fence = 1");
        let last = format!("UPDATE leases SET {column} = {}", i64::MAX);
        testkit::by_hand(&folder, &last);
        let before = files(&folder);
        let refused = open(&folder, None, &clock).err();
        assert_eq!(refused, Some(OpenError::Failed(why)), "{column}");
        assert_eq!(files(&folder)["home.db"], before["home.db"], "{column}");
    }
}

/// A clock that shows the last time there is leaves none for a lease to end.
#[tokio::test]
async fn a_lease_that_would_have_no_end_is_not_taken() {
    let spent = || {
        let clock = testkit::clock();
        clock.advance_ms(u64::MAX - testkit::EPOCH.0);
        assert_eq!(clock.now().0, u64::MAX);
        clock
    };
    let folder = Folder::new();
    let refused = Some(OpenError::Failed(StoreError::Internal));
    // Where there is no home yet, and where there is one.
    assert_eq!(open(&folder, None, &spent()).err(), refused);
    let first = open(&folder, None, &testkit::clock()).unwrap();
    assert_eq!(first.standing, FileStanding::Fresh);
    first.lease.release().await.unwrap();
    assert_eq!(open(&folder, None, &spent()).err(), refused);
    let next = open(&folder, None, &testkit::clock()).unwrap();
    assert_eq!(next.store.generation().get(), 2);
}

/// The writer still writes a table whose index is gone.
async fn note_by_hand(store: &Store) {
    let done = store.write(Lane::Normal, |tx| {
        let grant = testkit::athanor(tx, ids().0);
        // This home was opened without its statement.
        assert_eq!(add(&tx.athanor(&grant), 2, "b"), Err(StoreError::Internal));
        Ok::<_, StoreError>(())
    });
    done.await.unwrap();
}

#[tokio::test]
async fn a_home_is_shut_to_every_other_user() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let opening = open(&folder, None, &clock).unwrap();
    note(&opening.store, 1).await.unwrap();
    let mode = |path: &Path| path.metadata().unwrap().mode() & 0o777;
    assert_eq!(mode(&folder), 0o700);
    for file in ["home.db", "home.db-wal", "home.db-shm", "lock"] {
        assert_eq!(mode(&folder.join(file)), 0o600, "{file}");
    }
    opening.lease.release().await.unwrap();
    for shared in [0o750, 0o705, 0o701, 0o500, 0o2700, 0o1700] {
        std::fs::set_permissions(&*folder, Permissions::from_mode(shared)).unwrap();
        let refused = open(&folder, None, &clock).err();
        assert_eq!(refused, Some(OpenError::Exposed));
        std::fs::set_permissions(&*folder, Permissions::from_mode(0o700)).unwrap();
        // Nor is what holds its blobs, or anything where that should be.
        let blobs = folder.join("blobs");
        std::fs::set_permissions(&blobs, Permissions::from_mode(shared)).unwrap();
        let before = files(&folder);
        assert_eq!(open(&folder, None, &clock).err(), Some(OpenError::Exposed));
        assert_eq!(files(&folder), before);
        std::fs::set_permissions(&blobs, Permissions::from_mode(0o700)).unwrap();
        // Nor anything in it that is the home's.
        let scope = blobs.join(athanor_scope().to_string());
        if !scope.exists() {
            made(&scope);
        }
        for within in [blobs.join("staging"), scope] {
            std::fs::set_permissions(&within, Permissions::from_mode(shared)).unwrap();
            assert_eq!(open(&folder, None, &clock).err(), Some(OpenError::Exposed));
            assert_eq!(files(&folder), before);
            std::fs::set_permissions(&within, Permissions::from_mode(0o700)).unwrap();
        }
    }
}

/// A folder whose group is handed on to what is made in it hands on that as
/// well, and what is a home's has none of it.
#[tokio::test]
async fn a_home_takes_nothing_over_from_the_folder_it_is_made_in() {
    let (around, clock) = (Folder::new(), testkit::clock());
    made(&around);
    std::fs::set_permissions(&*around, Permissions::from_mode(0o2700)).unwrap();
    let mode = |path: &Path| path.metadata().unwrap().mode() & 0o7777;
    // The control: this is what such a folder does.
    let other = around.join("other");
    std::fs::create_dir(&other).unwrap();
    assert_eq!(mode(&other) & 0o2000, 0o2000);
    let home = around.join("home");
    for _ in 0..2 {
        let opening = testkit::opening_in(&home, None, DOMAINS, &clock).unwrap();
        for folder in [&home, &home.join("blobs"), &home.join("blobs/staging")] {
            assert_eq!(mode(folder), 0o700, "{}", folder.display());
        }
        opening.lease.release().await.unwrap();
    }
}

/// Each file there is, one after the other: also those SQLite makes, and the
/// blobs. Nor is any of them a program.
#[tokio::test]
async fn a_home_with_a_file_that_is_not_for_its_user_alone_is_not_opened() {
    let (folder, copy, clock) = (Folder::new(), Folder::new(), testkit::clock());
    let opening = open(&folder, None, &clock).unwrap();
    note(&opening.store, 1).await.unwrap();
    // As one that was cut off leaves it, with its journal.
    made(&copy);
    made(&copy.join("blobs"));
    let blob = Path::new("blobs").join(athanor_scope().to_string());
    made(&copy.join(&blob));
    let blob = blob.join("00".repeat(32));
    written(&copy.join(&blob), "a blob");
    for name in ["home.db", "home.db-wal", "home.db-shm", "lock", "reserve"] {
        written(&copy.join(name), std::fs::read(folder.join(name)).unwrap());
    }
    let mode = |path: &Path| path.metadata().unwrap().mode() & 0o7777;
    let names = ["home.db", "home.db-wal", "home.db-shm", "lock", "reserve"].map(Path::new);
    for name in names.into_iter().chain([&*blob]) {
        for shared in [0o644, 0o604, 0o620, 0o700, 0o400, 0o1600, 0o4600] {
            let at = copy.join(name);
            std::fs::set_permissions(&at, Permissions::from_mode(shared)).unwrap();
            let before = files(&copy);
            let refused = open(&copy, None, &clock).err();
            assert_eq!(refused, Some(OpenError::Exposed), "{}", name.display());
            assert_eq!((files(&copy), mode(&at)), (before, shared));
            std::fs::set_permissions(&at, Permissions::from_mode(0o600)).unwrap();
        }
    }
    // What was being made is cleared away, whoever could read it.
    let half = copy.join("reserve.part.act_gone");
    std::fs::write(&half, "half").unwrap();
    std::fs::set_permissions(&half, Permissions::from_mode(0o644)).unwrap();
    let whole = open(&copy, None, &clock).unwrap();
    assert_eq!(count(&whole.store).await, Ok(Some(Num(1))));
    assert!(!half.exists());
}

/// Whoever still reads as the home is let go of has read what is another's.
#[tokio::test]
async fn a_reader_that_ends_after_its_home_was_let_go_has_read_nothing() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let opening = open(&folder, None, &clock).unwrap();
    note(&opening.store, 1).await.unwrap();
    let (began, reading) = tokio::sync::oneshot::channel();
    let (free, held) = std::sync::mpsc::channel::<()>();
    let reads = opening.store.clone();
    let reader = tokio::spawn(async move {
        let read = reads.read(move |tx| {
            let found = notes(&tx.athanor(&testkit::athanor(tx, ids().0)))?;
            began.send(()).unwrap();
            let _ = held.recv();
            Ok::<_, StoreError>(found)
        });
        read.await
    });
    reading.await.unwrap();
    let releasing = tokio::spawn(opening.lease.release());
    // It is let go of by the row, before every connection is closed.
    let next = soon(async {
        loop {
            match open(&folder, None, &clock) {
                Ok(next) => break next,
                Err(why) => assert_eq!(why, OpenError::Held),
            }
            tokio::task::yield_now().await;
        }
    });
    let next = next.await;
    note(&next.store, 2).await.unwrap();
    drop(free);
    assert_eq!(reader.await.unwrap(), Err(StoreError::NotOwner));
    assert_eq!(soon(releasing).await.unwrap(), Ok(()));
    assert_eq!(count(&next.store).await, Ok(Some(Num(2))));
}

/// Someone has to change something first, and is told so.
#[tokio::test]
async fn a_home_whose_files_the_machine_keeps_from_it_is_denied() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    // The folder it would be made in is not to be written.
    made(&folder);
    let home = folder.join("home");
    let opens = || testkit::opening_in(&home, None, DOMAINS, &clock);
    std::fs::set_permissions(&*folder, Permissions::from_mode(0o500)).unwrap();
    let refused = opens().err();
    std::fs::set_permissions(&*folder, Permissions::from_mode(0o700)).unwrap();
    assert_eq!(refused, Some(OpenError::Denied));
    assert!(opens().is_ok());
}

#[tokio::test]
async fn a_restore_is_declared_until_the_commit_that_did_it() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let first = admitted(open(&folder, None, &clock).unwrap()).await;
    first.lease.release().await.unwrap();
    let [declared, other] = [4, 5].map(|n| RestoreId::mint(1, [n; 10]));
    let declare = format!("UPDATE server_meta SET restore_marker = '{declared}'");
    testkit::by_hand(&folder, &declare);
    let meta = || {
        let file = rusqlite::Connection::open(folder.join("home.db")).unwrap();
        let meta = "SELECT coalesce(restore_marker, ''), coalesce(last_restore_id, ''), \
                    authority_rev FROM server_meta";
        file.query_row(meta, [], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, i64>(2)?,
            ))
        })
        .unwrap()
    };
    // In a folder and in none.
    let placed = open(&folder, None, &clock).unwrap();
    let in_memory = home(&clock).await;
    testkit::declare_restore(&in_memory.store, declared);
    for (opening, on_disk) in [(placed, true), (in_memory, false)] {
        let cap = std::sync::Arc::new(opening.cap);
        let restores = |id: RestoreId, says: Result<(), StoreError>| {
            let cap = cap.clone();
            opening.store.write(Lane::Control, move |tx| {
                let security = tx.security(&cap);
                security.run(ADMIT, [("athanor_id", Value::Text("ath_new"))])?;
                security.reduces()?;
                security.restored(id)?;
                says
            })
        };
        // Another is not the one that is declared.
        let failed = Err(StoreError::Internal);
        assert_eq!(restores(other, Ok(())).await, failed);
        // Whatever comes to nothing leaves it declared, with all it did.
        let undone = Err(StoreError::Unavailable);
        assert_eq!(restores(declared, undone.clone()).await, undone);
        assert_eq!(restores(declared, Ok(())).await, Ok(()));
        // It is done once.
        let again = opening.store.write(Lane::Control, move |tx| {
            let rows = tx.security(&cap).read().one(ADMITTED, ())?;
            assert_eq!(rows, Some(Num(3)));
            tx.security(&cap).reduces()?;
            tx.security(&cap).restored(declared)
        });
        assert_eq!(again.await, failed);
        opening.lease.release().await.unwrap();
        if on_disk {
            assert_eq!(meta(), (String::new(), declared.to_string(), 1));
        }
    }
    let next = open(&folder, None, &clock).unwrap();
    assert_eq!(next.standing, FileStanding::Continued);
}

/// A file of the release before this one had no blobs.
#[tokio::test]
async fn a_file_from_before_an_arca_migration_is_brought_to_it() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let first = open(&folder, None, &clock).unwrap();
    note(&first.store, 1).await.unwrap();
    first.lease.release().await.unwrap();
    testkit::by_hand(
        &folder,
        "DROP TABLE blobs; DROP TABLE storage_reserve;
         DELETE FROM migrations WHERE domain = 'arca_' AND number = 2",
    );
    let next = open(&folder, None, &clock).unwrap();
    assert_eq!(count(&next.store).await, Ok(Some(Num(1))));
    assert_eq!(next.store.collect().await, Ok(0));
}

/// Where the home's folder really is, is for whoever set it up to say.
#[tokio::test]
async fn a_home_is_opened_through_a_link_to_its_folder() {
    let (folder, link, clock) = (Folder::new(), Folder::new(), testkit::clock());
    let first = open(&folder, None, &clock).unwrap();
    first.lease.release().await.unwrap();
    std::os::unix::fs::symlink(&*folder, &*link).unwrap();
    let linked = open(&link, Some(1), &clock).unwrap();
    assert_eq!(linked.store.generation().get(), 2);
    linked.lease.release().await.unwrap();
    std::fs::remove_file(&*link).unwrap();
}

#[tokio::test]
async fn a_file_that_is_no_homes_is_not_made_one() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let first = open(&folder, None, &clock).unwrap();
    first.lease.release().await.unwrap();
    let corrupt = |statement| Some(OpenError::Failed(StoreError::Corrupt { statement }));
    testkit::by_hand(&folder, "DROP TABLE leases");
    assert_eq!(open(&folder, None, &clock).err(), corrupt("leases"));
    std::fs::write(folder.join("home.db"), "no database at all, but some text").unwrap();
    assert_eq!(open(&folder, None, &clock).err(), corrupt("open"));
}

/// Neither the rows of a scope that was purged nor the words an index had
/// of them are left in the file.
#[tokio::test]
async fn what_was_purged_is_not_in_the_file() {
    const WORD: &str = "xylophonist";
    let holds = |folder: &Folder| {
        let files = files(folder).into_values();
        let word = WORD.as_bytes();
        files
            .map(|file| file.windows(word.len()).filter(|at| *at == word).count())
            .sum::<usize>()
    };
    let (folder, clock) = (Folder::new(), testkit::clock());
    let opening = open(&folder, None, &clock).unwrap();
    let mine = ids().0;
    let written = opening.store.write(Lane::Normal, move |tx| {
        add(&tx.athanor(&testkit::athanor(tx, mine)), 1, WORD)?;
        add(&tx.athanor(&testkit::athanor(tx, other())), 1, "a flautist")
    });
    written.await.unwrap();
    opening.lease.release().await.unwrap();
    // Once in the row, and once in the index.
    assert_eq!(holds(&folder), 2);
    let opening = open(&folder, None, &clock).unwrap();
    let cap = opening.cap;
    let purged = opening.store.write(Lane::Normal, move |tx| {
        let gone = PurgeCap::mint(&cap, tx, athanor_scope());
        tx.purge(&gone).rows::<NoteTables>(100)
    });
    assert_eq!(purged.await, Ok(arca::Purged::Done));
    opening.lease.release().await.unwrap();
    assert_eq!(holds(&folder), 0);
}

#[tokio::test]
async fn a_folder_is_one_homes_and_is_never_opened_as_another() {
    let folder = Folder::new();
    let [home, other] = [1, 2].map(|n| HomeId::mint([n; 10]));
    let first = Store::open(&folder, home, None, &[], None).await.unwrap();
    // The file that is made is the home's that was asked for.
    assert_eq!(first.store.home(), home);
    first.lease.release().await.unwrap();
    let before = files(&folder);
    let refused = Store::open(&folder, other, None, &[], None).await;
    assert_eq!(refused.err(), Some(OpenError::AnotherHome));
    assert_eq!(files(&folder), before);
    let again = Store::open(&folder, home, None, &[], None).await.unwrap();
    assert_eq!(again.store.home(), home);
    assert_eq!(again.store.generation().get(), 2);
    again.lease.release().await.unwrap();
}
