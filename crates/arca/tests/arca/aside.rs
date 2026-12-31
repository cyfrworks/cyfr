// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is asked of a home that nobody serves just now, and what of one that
//! somebody does.

use std::sync::Arc;

use arca::testkit::{check_in, declare_restore_in, holder_in, opening_aside, opening_in};
use arca::{DomainSpec, FileStanding, HolderId, OpenError, schema_fingerprint};
use prima::{Generation, Mark};

use super::opening::files;
use super::*;

/// How long an opening has the home without renewing.
const LEASE_MS: u64 = 15_000;

/// A home with a note that has a blob, closed.
async fn closed() -> (Folder, Clock) {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let opening = opening_in(&folder, None, DOMAINS, &clock).unwrap();
    let opening = admitted(opening).await;
    let blobs = opening.store.blobs(Arc::new(super::crash::Unlimited));
    let charge = blobs.charge(ids().0, 5).await.unwrap();
    let staged = blobs.stage(athanor_scope(), &charge, b"bytes".to_vec());
    let staged = staged.await.unwrap();
    let kept = opening.store.write(Lane::Normal, move |tx| {
        let rows = tx.athanor(&testkit::athanor(tx, ids().0));
        let blob = rows.publish_blob(staged, HolderId("one".to_owned()), charge)?;
        let row = [
            ("seq", Value::Integer(1)),
            ("body", Value::Text("kept")),
            ("body_blob", Value::Text(&blob.digest.to_string())),
            ("holder", Value::Text("one")),
        ];
        rows.run(ATTACH, row).map(drop)
    });
    kept.await.unwrap();
    opening.lease.release().await.unwrap();
    (folder, clock)
}

#[tokio::test]
async fn who_has_a_home_is_told_and_nothing_is_written_for_it() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    assert_eq!(holder_in(&folder, &clock), Ok(None));
    let opening = opening_in(&folder, None, DOMAINS, &clock).unwrap();
    let before = files(&folder);
    let holder = holder_in(&folder, &clock).unwrap().unwrap();
    assert_eq!(holder.activation, opening.store.activation());
    assert_eq!(holder.generation, Some(Generation::FIRST));
    assert_eq!(holder.release, env!("CARGO_PKG_VERSION"));
    assert_eq!(holder.until.0, clock.now().0 + LEASE_MS);
    assert_eq!(files(&folder), before);
    // One that does not renew has it until its lease runs out, whatever
    // became of its process.
    clock.pass_ms(LEASE_MS - 1);
    assert!(holder_in(&folder, &clock).unwrap().is_some());
    clock.pass_ms(1);
    assert_eq!(holder_in(&folder, &clock), Ok(None));
    drop(opening);

    let (folder, clock) = closed().await;
    let before = files(&folder);
    assert_eq!(holder_in(&folder, &clock), Ok(None));
    assert_eq!(files(&folder), before);
    testkit::by_hand(
        &folder,
        "UPDATE server_meta SET home_id = 'ponmlkjihgfedcba'",
    );
    assert_eq!(holder_in(&folder, &clock), Err(OpenError::AnotherHome));
}

#[tokio::test]
async fn a_restore_is_declared_of_a_home_that_nobody_has() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let declares = || declare_restore_in(&folder, DOMAINS, &clock);
    // None is made for it.
    assert_eq!(declares(), Err(OpenError::Absent));
    assert!(!folder.exists());
    let first = opening_in(&folder, None, DOMAINS, &clock).unwrap();
    assert_eq!(declares(), Err(OpenError::Held));
    first.lease.release().await.unwrap();

    let one = declares().unwrap();
    // Again, before anybody saw the first: it is another restore.
    clock.advance_ms(1);
    let other = declares().unwrap();
    assert_ne!(one, other);
    let floor = Generation::new(9);
    let opening = opening_in(&folder, floor, DOMAINS, &clock).unwrap();
    assert_eq!(opening.standing, FileStanding::RestoreDeclared(other));
    assert_eq!(opening.store.generation().get(), 10);
    opening.lease.release().await.unwrap();
}

#[tokio::test]
async fn a_restore_is_declared_on_a_disk_that_is_nearly_full() {
    let (folder, clock) = closed().await;
    assert!(folder.join("reserve").exists());
    clock.leave_free(0);
    let declared = declare_restore_in(&folder, DOMAINS, &clock).unwrap();
    // By what the home had kept free for it.
    assert!(!folder.join("reserve").exists());
    let opening = opening_in(&folder, None, DOMAINS, &clock).unwrap();
    assert_eq!(opening.standing, FileStanding::RestoreDeclared(declared));
    opening.lease.release().await.unwrap();
}

/// The last of them another start of the machine has, for as long as its lease
/// says.
#[tokio::test]
async fn a_file_that_cannot_be_opened_is_not_declared_either_and_stays_as_it_is() {
    let (folder, clock) = closed().await;
    for (breaks, mends, why) in [
        (
            "INSERT INTO migrations VALUES ('note_', 99, 'sha256:00', '9.9.9', 1)",
            "DELETE FROM migrations WHERE number = 99",
            OpenError::UnknownMigration {
                domain: "note_".to_owned(),
                name: "0099".to_owned(),
            },
        ),
        (
            "UPDATE server_meta SET home_id = 'ponmlkjihgfedcba'",
            "UPDATE server_meta SET home_id = 'aaaaaaaaaaaaaaaa'",
            OpenError::AnotherHome,
        ),
        (
            "UPDATE leases SET activation = 'act_01a09fee-045b-770b-b745-a62792bb8800', \
             boot_id = 'another start', expires_wall_ms = 9223372036854775807",
            "UPDATE leases SET activation = NULL",
            OpenError::Held,
        ),
    ] {
        testkit::by_hand(&folder, breaks);
        let before = files(&folder);
        let declared = declare_restore_in(&folder, DOMAINS, &clock);
        assert_eq!(declared, Err(why.clone()));
        assert_eq!(check_in(&folder, DOMAINS, &clock), Err(why));
        assert_eq!(files(&folder), before);
        testkit::by_hand(&folder, mends);
    }
    assert_eq!(check_in(&folder, DOMAINS, &clock), Ok(()));
}

#[tokio::test]
async fn a_home_that_is_opened_aside_does_not_hide_that_its_file_is_old() {
    let (folder, clock) = closed().await;
    let served = Generation::new(2).unwrap();
    for _ in 0..3 {
        let aside = opening_aside(&folder, DOMAINS, &clock).unwrap();
        assert_eq!(aside.store.generation(), Generation::FIRST);
        let write = aside.store.write(Lane::Normal, |_| Ok::<_, StoreError>(()));
        assert_eq!(write.await, Ok(()));
        // Nobody else has it meanwhile, to serve it or for this.
        let other = opening_aside(&folder, DOMAINS, &clock);
        assert_eq!(other.err(), Some(OpenError::Held));
        let other = opening_in(&folder, None, DOMAINS, &clock);
        assert_eq!(other.err(), Some(OpenError::Held));
        aside.lease.release().await.unwrap();
    }
    let serves = opening_in(&folder, Some(served), DOMAINS, &clock);
    let row = Some(Mark::of(Generation::FIRST));
    let floor = Mark::of(served);
    assert_eq!(serves.err(), Some(OpenError::RolledBack { row, floor }));

    // One that is restored is nobody's to change until it is served.
    let declared = declare_restore_in(&folder, DOMAINS, &clock).unwrap();
    let before = files(&folder);
    let aside = opening_aside(&folder, DOMAINS, &clock);
    assert_eq!(aside.err(), Some(OpenError::RestoreDeclared));
    assert_eq!(files(&folder), before);
    let serves = opening_in(&folder, Some(served), DOMAINS, &clock).unwrap();
    assert_eq!(serves.standing, FileStanding::RestoreDeclared(declared));
    assert_eq!(serves.store.generation().get(), 3);
    // It may be alive, though its lease ran out: its lock says so.
    clock.pass_ms(LEASE_MS);
    let aside = opening_aside(&folder, DOMAINS, &clock);
    assert_eq!(aside.err(), Some(OpenError::Held));
}

/// It may be made in the place of one that was served, and is gone.
#[tokio::test]
async fn a_home_that_is_made_aside_was_served_by_nobody() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    for standing in [FileStanding::Fresh, FileStanding::Continued] {
        let aside = opening_aside(&folder, DOMAINS, &clock).unwrap();
        assert_eq!(aside.standing, standing);
        let holder = holder_in(&folder, &clock).unwrap().unwrap();
        assert_eq!(holder.generation, None);
        aside.lease.release().await.unwrap();
    }
    let before = files(&folder);
    for floor in [1, 7].map(|floor| Generation::new(floor).unwrap()) {
        let serves = opening_in(&folder, Some(floor), DOMAINS, &clock);
        let refused = OpenError::RolledBack {
            row: None,
            floor: Mark::of(floor),
        };
        assert_eq!(serves.err(), Some(refused));
        assert_eq!(files(&folder), before);
    }
    // Where none was served, it is the first.
    let first = opening_in(&folder, None, DOMAINS, &clock).unwrap();
    assert_eq!(first.store.generation(), Generation::FIRST);
    assert_eq!(first.standing, FileStanding::Continued);
    first.lease.release().await.unwrap();

    // One that says it was restored is served past the others.
    let folder = Folder::new();
    let aside = opening_aside(&folder, DOMAINS, &clock).unwrap();
    aside.lease.release().await.unwrap();
    let declared = declare_restore_in(&folder, DOMAINS, &clock).unwrap();
    let floor = Generation::new(7);
    let serves = opening_in(&folder, floor, DOMAINS, &clock).unwrap();
    assert_eq!(serves.standing, FileStanding::RestoreDeclared(declared));
    assert_eq!(serves.store.generation().get(), 8);
}

/// A file of an earlier release says which migrations it had, and is as they
/// make it. One that says otherwise is refused by whoever would open it, and
/// is not told to be whole.
#[tokio::test]
async fn a_file_whose_migrations_are_not_what_made_it_is_not_whole() {
    let (folder, clock) = closed().await;
    let checked = || match check_in(&folder, DOMAINS, &clock) {
        Ok(()) => None,
        Err(OpenError::Refused { statement, why }) => Some((statement, why)),
        Err(other) => panic!("{other:?}"),
    };
    let forgets = |of: &str| {
        let (whole, kept) = (folder.join("home.db"), folder.join("kept"));
        std::fs::copy(&whole, &kept).unwrap();
        testkit::by_hand(&folder, &format!("DELETE FROM migrations WHERE {of}"));
        let refused = checked().unwrap_or_else(|| panic!("without {of} it is told to be whole"));
        std::fs::rename(&kept, &whole).unwrap();
        refused
    };
    // None of a domain's, whose tables are there.
    let (_, why) = forgets("domain = 'note_'");
    assert!(
        why.ends_with("is there, and no migration it had makes it"),
        "{why}"
    );
    // The first, and not the one after it.
    let none_before = "was run, and the one before it was not".to_owned();
    let first = forgets("domain = 'note_' AND number = 1");
    assert_eq!(first, ("0002_book_colour", none_before));
    // The last, of which a column is there; and Arca's own, of which none is.
    let (_, why) = forgets("domain = 'note_' AND number = 2");
    assert!(why.contains("note_books"), "{why}");
    forgets("domain = 'arca_' AND number = 3");
    assert_eq!(checked(), None);
    // Nor is one whose table is gone, though a release before had it.
    testkit::by_hand(
        &folder,
        "DELETE FROM migrations WHERE domain = 'note_' AND number = 2",
    );
    testkit::by_hand(&folder, "DROP INDEX note_books_title");
    let (_, why) = checked().expect("a column is there that no migration it had makes");
    assert_eq!(
        why,
        "table note_books is not as the migrations it had make it"
    );
    testkit::by_hand(&folder, "ALTER TABLE note_books DROP COLUMN colour");
    assert_eq!(checked(), None);
    testkit::by_hand(&folder, "DROP TABLE note_marks");
    let (_, why) = checked().unwrap();
    assert!(
        why.ends_with("is not there, and a migration it had makes it"),
        "{why}"
    );
}

#[tokio::test]
async fn a_file_of_an_earlier_release_is_whole() {
    let clock = testkit::clock();
    // Before the last migration of a domain, and before there was that domain.
    let notes = DomainSpec {
        migrations: &NOTES.migrations[..1],
        ..NOTES
    };
    for domains in [&[PEOPLE, notes][..], &[PEOPLE]] {
        let folder = Folder::new();
        let opening = opening_in(&folder, None, domains, &clock).unwrap();
        opening.lease.release().await.unwrap();
        let before = files(&folder);
        assert_eq!(check_in(&folder, DOMAINS, &clock), Ok(()));
        assert_eq!(files(&folder), before);
        let opening = opening_in(&folder, None, DOMAINS, &clock).unwrap();
        opening.lease.release().await.unwrap();
        assert_eq!(check_in(&folder, DOMAINS, &clock), Ok(()));
    }
}

/// Of this release and of an earlier one. Each opens or is refused by whoever
/// would serve it, and is not told to be whole either way.
#[tokio::test]
async fn a_file_that_is_not_as_its_migrations_make_it_is_not_whole() {
    // A note that has a blob, on a home before the last migration of notes.
    let (now, earlier) = (closed().await, closed().await);
    testkit::by_hand(
        &earlier.0,
        "DROP INDEX note_books_title; ALTER TABLE note_books DROP COLUMN colour; \
         DELETE FROM migrations WHERE domain = 'note_' AND number = 2",
    );
    let marks = "scope_id TEXT NOT NULL, seq INTEGER NOT NULL, mark TEXT NOT NULL, \
                 PRIMARY KEY (scope_id, seq, mark)";
    let to_items = "FOREIGN KEY (scope_id, seq) REFERENCES note_items (scope_id, seq)";
    let remade = |made: String| format!("DROP TABLE note_marks; CREATE TABLE note_marks ({made}");
    let cascades = format!("{marks}, {to_items} ON DELETE CASCADE)");
    let not_as = "is not as the migrations it had make it";
    for (folder, clock) in [&now, &earlier] {
        let checked = || match check_in(folder, DOMAINS, clock) {
            Ok(()) => None,
            Err(OpenError::Refused { statement, why }) => Some(format!("{statement}: {why}")),
            Err(other) => panic!("{other:?}"),
        };
        assert_eq!(checked(), None);
        let breaks = |sql: &str| {
            let (whole, kept) = (folder.join("home.db"), folder.join("kept"));
            std::fs::copy(&whole, &kept).unwrap();
            testkit::by_hand(folder, sql);
            let why = checked();
            std::fs::rename(&kept, &whole).unwrap();
            why.unwrap_or_else(|| panic!("with {sql} it is told to be whole"))
        };
        for (sql, why) in [
            // As it was, but for one thing it holds its rows to.
            (
                remade(cascades.clone()),
                format!("table note_marks {not_as}"),
            ),
            (
                remade(format!("{marks}, {to_items}) STRICT")),
                format!("table note_marks {not_as}"),
            ),
            (
                remade(format!("{cascades} STRICT, WITHOUT ROWID")),
                format!("table note_marks {not_as}"),
            ),
            (
                remade(format!(
                    "{}) STRICT",
                    cascades.trim_end_matches(')').replace(
                        "PRIMARY KEY (scope_id, seq, mark)",
                        "PRIMARY KEY (scope_id, seq)"
                    )
                )),
                format!("table note_marks {not_as}"),
            ),
            (
                "ALTER TABLE note_offers DROP COLUMN sender".to_owned(),
                format!("table note_offers {not_as}"),
            ),
            (
                "DROP INDEX outbox_age".to_owned(),
                "index outbox_age is not there, and a migration it had makes it".to_owned(),
            ),
            (
                "DROP INDEX blobs_staged; \
                 CREATE INDEX blobs_staged ON blobs (scope_id, digest)"
                    .to_owned(),
                format!("index blobs_staged {not_as}"),
            ),
            (
                "CREATE TRIGGER keeps BEFORE DELETE ON note_marks \
                 BEGIN SELECT RAISE(ABORT, 'no'); END"
                    .to_owned(),
                "trigger keeps is there, and no migration it had makes it".to_owned(),
            ),
        ] {
            assert_eq!(breaks(&sql), format!("migrations: {why}"));
        }
        // What its rows refer to is looked at in each of its tables.
        for sql in ["UPDATE blobs SET held_by = 'two'", "DELETE FROM blobs"] {
            let why = "note_items: body_blob is of a blob that nobody holds for it";
            assert_eq!(breaks(sql), why);
        }
        // Nor is a column in another case the one that is looked for, though it
        // is to SQLite: what is kept by it would be passed over.
        for sql in [
            "ALTER TABLE blobs RENAME COLUMN digest TO DIGEST; DELETE FROM blobs",
            "ALTER TABLE note_items RENAME COLUMN body_blob TO BODY_BLOB; DELETE FROM blobs",
            &remade(cascades.replace("mark TEXT", "mark text") + " STRICT"),
            &remade(cascades.replace("KEY (scope_id, seq) ", "KEY (SCOPE_ID, seq) ") + " STRICT"),
        ] {
            assert!(breaks(sql).ends_with(not_as), "{sql}");
        }
        // However the text is spaced and quoted by which a table is made.
        let spelled = "DROP TABLE note_marks; CREATE TABLE \"note_marks\" (  -- As it was.\n \
             scope_id TEXT  NOT NULL, [seq] INTEGER NOT NULL, mark TEXT NOT NULL, \
             PRIMARY KEY (scope_id,seq,mark), FOREIGN KEY (scope_id, seq) \
             REFERENCES note_items (scope_id, seq) ON DELETE CASCADE)STRICT";
        testkit::by_hand(folder, spelled);
        assert_eq!(checked(), None);
    }
    let (earlier, clock) = earlier;
    let opening = opening_in(&earlier, None, DOMAINS, &clock).unwrap();
    opening.lease.release().await.unwrap();
    assert_eq!(check_in(&earlier, DOMAINS, &clock), Ok(()));
}

/// Whether the home of `folder` is whole.
fn is_whole(folder: &Folder, clock: &Clock) -> Result<(), &'static str> {
    match check_in(folder, DOMAINS, clock) {
        Ok(()) => Ok(()),
        Err(OpenError::Failed(StoreError::Corrupt { statement })) => Err(statement),
        Err(OpenError::Refused { statement, .. }) => Err(statement),
        Err(other) => panic!("{other:?}"),
    }
}

#[tokio::test]
async fn a_home_is_checked_down_to_the_bytes_of_its_blobs_and_nothing_is_written() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let checked = check_in(&folder, DOMAINS, &clock);
    assert_eq!(checked, Err(OpenError::Absent));
    let opening = opening_in(&folder, None, DOMAINS, &clock).unwrap();
    let checked = check_in(&folder, DOMAINS, &clock);
    assert_eq!(checked, Err(OpenError::Held));
    opening.lease.release().await.unwrap();

    let (folder, clock) = closed().await;
    let before = files(&folder);
    assert_eq!(is_whole(&folder, &clock), Ok(()));
    assert_eq!(files(&folder), before);

    let [blob] = &blobs::files_of(&folder)[..] else {
        panic!("it has one")
    };
    let blob = folder.join("blobs").join(blob);
    for bytes in [&b"other"[..], b"byte"] {
        std::fs::write(&blob, bytes).unwrap();
        assert_eq!(is_whole(&folder, &clock), Err("blobs"));
    }
    std::fs::remove_file(&blob).unwrap();
    assert_eq!(is_whole(&folder, &clock), Err("blobs"));
    std::fs::write(&blob, "bytes").unwrap();
    std::fs::set_permissions(&blob, Permissions::from_mode(0o600)).unwrap();
    assert_eq!(is_whole(&folder, &clock), Ok(()));

    // A row that has a blob nobody holds for it.
    for (breaks, mends) in [
        (
            "UPDATE blobs SET held_by = 'two'",
            "UPDATE blobs SET held_by = 'one'",
        ),
        (
            "UPDATE blobs SET state = 'dropping'",
            "UPDATE blobs SET state = 'live'",
        ),
    ] {
        testkit::by_hand(&folder, breaks);
        assert_eq!(is_whole(&folder, &clock), Err("note_items"));
        testkit::by_hand(&folder, mends);
        assert_eq!(is_whole(&folder, &clock), Ok(()));
    }
    // One that refers to a row that is not there.
    let dangles = "PRAGMA foreign_keys = OFF; UPDATE note_items SET answers = 7";
    testkit::by_hand(&folder, dangles);
    assert_eq!(is_whole(&folder, &clock), Err("foreign_key_check"));
    testkit::by_hand(&folder, "UPDATE note_items SET answers = NULL");

    let file = folder.join("home.db");
    let mut bytes = std::fs::read(&file).unwrap();
    let end = bytes.len() - 64;
    bytes[4096..end].fill(0xff);
    std::fs::write(&file, bytes).unwrap();
    assert!(is_whole(&folder, &clock).is_err());
}

#[test]
fn a_schema_is_told_by_every_migration_of_every_domain() {
    let whole = schema_fingerprint(DOMAINS);
    let is_digit = |b: u8| b.is_ascii_digit() || (b'a'..=b'f').contains(&b);
    assert!(whole.len() == 64 && whole.bytes().all(is_digit));
    assert_eq!(schema_fingerprint(DOMAINS), whole);
    let fewer: Vec<&[DomainSpec]> = vec![&[], &DOMAINS[..1], &DOMAINS[1..]];
    for some in fewer {
        assert_ne!(schema_fingerprint(some), whole);
    }
}

#[tokio::test]
async fn whether_a_consumer_is_behind_is_told_until_it_passed_or_gave_up() {
    let clock = testkit::clock();
    let store = home(&clock).await.store;
    assert_eq!(store.is_behind().await, Ok(false));
    let emits = store.write(Lane::Normal, |tx| {
        let rows = tx.athanor(&testkit::athanor(tx, ids().0));
        rows.emit(changed("1", serde_json::json!({ "note": 1 })))
    });
    emits.await.unwrap();
    assert_eq!(store.is_behind().await, Ok(true));
    let copier = Arc::new(Copier);
    while store.is_behind().await.unwrap() {
        store.deliver(&copier).await.unwrap();
    }
    assert_eq!(store.deliver(&copier).await, Ok(arca::Delivery::Idle));
}

#[tokio::test]
async fn what_waits_in_each_queue_is_told() {
    let (folder, clock) = (Folder::new(), testkit::clock());
    let opening = opening_in(&folder, None, DOMAINS, &clock).unwrap();
    let store = &opening.store;
    let (lets_go, held) = std::sync::mpsc::channel::<()>();
    let (at_work, is_at_work) = tokio::sync::oneshot::channel();
    let writes = |lane, work: Box<dyn FnOnce() + Send>| {
        let store = store.clone();
        tokio::spawn(async move {
            let done = store.write(lane, move |_| {
                work();
                Ok::<_, StoreError>(())
            });
            drop(done.await);
        })
    };
    let work = move || {
        at_work.send(()).unwrap();
        let _ = held.recv();
    };
    let mut all = vec![writes(Lane::Normal, Box::new(work))];
    is_at_work.await.unwrap();
    all.extend([Lane::Normal, Lane::Audit, Lane::Normal].map(|lane| writes(lane, Box::new(|| {}))));
    let waits = |of: &str| {
        let waits = store.waits().into_iter().find(|(name, _)| *name == of);
        waits.unwrap().1
    };
    while (waits("normal").jobs, waits("audit").jobs) != (2, 1) {
        tokio::task::yield_now().await;
    }
    assert_eq!((waits("control").jobs, waits("reads").jobs), (0, 0));
    tokio::time::sleep(std::time::Duration::from_millis(5)).await;
    assert!(waits("normal").longest.as_millis() >= 5);
    lets_go.send(()).unwrap();
    for one in all {
        one.await.unwrap();
    }
    assert_eq!(waits("normal"), arca::Waits::default());
    opening.lease.release().await.unwrap();
}
