// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Who gets a home, and what is written to it before they do.

use std::collections::BTreeMap;
use std::fs::Permissions;
use std::os::unix::fs::{MetadataExt as _, PermissionsExt as _};

use arca::{FileStanding, LeaseLost, OpenError};
use prima::{Generation, RestoreId};

use super::*;

const LEASE_MS: u64 = 15_000;

fn open(folder: &Folder, floor: Option<u64>, clock: &Clock) -> Result<Opening, OpenError> {
    let floor = floor.map(|floor| Generation::new(floor).unwrap());
    testkit::opening_in(folder, floor, DOMAINS, clock)
}

/// Every file of the home, but for what SQLite shares between connections.
/// That one is not even looked at: closing it would let go of their locks.
fn files(folder: &Folder) -> BTreeMap<String, Vec<u8>> {
    let files = std::fs::read_dir(&**folder).unwrap();
    let files = files.map(|file| file.unwrap());
    let kept = files.filter(|file| file.file_name() != "home.db-shm");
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
    assert_eq!(left, ["home.db", "lock"]);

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
        row: Generation::FIRST,
        floor: Generation::new(2).unwrap(),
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

/// The journal of a home that was cut off holds commits its file does not
/// yet. Closing it would fold them in.
#[tokio::test]
async fn a_refusal_leaves_the_journal_of_a_home_that_was_cut_off() {
    let (folder, copy, clock) = (Folder::new(), Folder::new(), testkit::clock());
    let first = open(&folder, None, &clock).unwrap();
    note(&first.store, 1).await.unwrap();
    std::fs::create_dir(&*copy).unwrap();
    std::fs::set_permissions(&*copy, Permissions::from_mode(0o700)).unwrap();
    for (name, bytes) in files(&folder) {
        std::fs::write(copy.join(name), bytes).unwrap();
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
    clock.pass_ms(LEASE_MS - 1);
    assert_eq!(open(&folder, None, &clock).err(), Some(OpenError::Held));
    note(&stale.store, 2).await.unwrap();

    clock.pass_ms(1);
    // Its own time ran out before anyone else came.
    assert_eq!(note(&stale.store, 3).await, Err(StoreError::NotOwner));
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
    assert_eq!(stale.lease.renew().await, Err(LeaseLost));
    assert_eq!(stale.lease.release().await, Err(LeaseLost));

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
async fn a_lease_that_is_renewed_does_not_run_out() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let mut opening = open(&folder, None, &clock).unwrap();
    for _ in 0..5 {
        clock.pass_ms(LEASE_MS - 1);
        opening.lease.renew().await.unwrap();
    }
    note(&opening.store, 1).await.unwrap();
    clock.pass_ms(LEASE_MS);
    assert_eq!(opening.lease.renew().await, Err(LeaseLost));
}

/// An opening that took the home without the lock gets it when it can, so
/// that a third does not take a living one for dead.
#[tokio::test]
async fn one_that_took_over_holds_the_lock_once_the_stale_one_is_gone() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let stale = open(&folder, None, &clock).unwrap();
    clock.pass_ms(LEASE_MS);
    let mut next = open(&folder, None, &clock).unwrap();
    assert_eq!(stale.lease.release().await, Err(LeaseLost));
    next.lease.renew().await.unwrap();
    assert_eq!(open(&folder, None, &clock).err(), Some(OpenError::Held));
    note(&next.store, 1).await.unwrap();
}

#[tokio::test]
async fn a_file_with_a_migration_this_release_does_not_know_is_refused() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let first = open(&folder, None, &clock).unwrap();
    first.lease.release().await.unwrap();
    let whole = files(&folder);
    let unknown = |domain: &str, name: &str| {
        Some(OpenError::UnknownMigration {
            domain: domain.to_owned(),
            name: name.to_owned(),
        })
    };
    let added = "INSERT INTO migrations VALUES ('note_', 3, 'sha256:00', '9.9.9', 1)";
    let changed = "UPDATE migrations SET digest = 'sha256:00' WHERE number = 2";
    let gone = "UPDATE migrations SET domain = 'gone_' WHERE number = 2";
    let own = "INSERT INTO migrations VALUES ('arca_', 2, 'sha256:00', '9.9.9', 1)";
    for (sql, refused) in [
        (added, unknown("note_", "0003")),
        (changed, unknown("note_", "0002")),
        (gone, unknown("gone_", "0002")),
        (own, unknown("arca_", "0002")),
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
             INSERT INTO note_items VALUES ('{athanor}', 1, NULL, 'an old kite', NULL);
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
    for shared in [0o750, 0o705, 0o701] {
        std::fs::set_permissions(&*folder, Permissions::from_mode(shared)).unwrap();
        let refused = open(&folder, None, &clock).err();
        assert_eq!(refused, Some(OpenError::Failed(StoreError::Unavailable)));
    }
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
