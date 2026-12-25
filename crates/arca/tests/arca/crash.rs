// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a home comes to when its process ends at any of its writes.
//!
//! This test's own program is started again as a process that keeps notes
//! and blobs (`the_process_that_is_ended`), and ends itself with a kill at
//! one `Point`. The home is opened again after, and what that process had
//! been told is held to what is there.

use std::collections::{BTreeMap, BTreeSet};
use std::io::Write as _;
use std::os::unix::process::ExitStatusExt as _;
use std::process::{Command, Output};
use std::sync::Arc;

use arca::testkit::{MARK, Point, look_at_disk};
use arca::{BlobRef, Delivery, FileStanding, HolderId, Quota, ReserveState};
use prima::digest::Digest;
use prima::limits::CapacityCeiling;
use prima::task::BoxFuture;

use super::*;

struct Unlimited;

impl Quota for Unlimited {
    fn ceiling(&self, _payer: AthanorId) -> BoxFuture<'_, Result<CapacityCeiling, Refusal>> {
        Box::pin(async { Ok(CapacityCeiling::Unlimited) })
    }
}

/// What the process is told by its environment: the home's folder, and the
/// place among `Point::ALL`, whether after, and how many times it goes past.
const ENDS: &str = "ARCA_TEST_ENDS_AT";
const FOLDER: &str = "ARCA_TEST_FOLDER";

/// How many notes it keeps. Each third one lets go of the one before it.
const NOTES_KEPT: i64 = 5;

/// Two notes hold the same bytes.
fn bytes(number: i64) -> Vec<u8> {
    format!("the bytes of {}", number % 4).into_bytes()
}

/// Where the process says what it was told is done.
fn told(folder: &Path) -> std::path::PathBuf {
    folder.with_extension("told")
}

fn athanor(number: i64) -> HolderId {
    HolderId(format!("note-{number}"))
}

/// The other process. It does nothing where nobody started it as one.
#[tokio::test]
async fn the_process_that_is_ended() {
    let (Some(folder), Some(ends)) = (std::env::var_os(FOLDER), std::env::var_os(ENDS)) else {
        return;
    };
    let ends = ends.into_string().unwrap();
    let ends: Vec<usize> = ends.split(' ').map(|it| it.parse().unwrap()).collect();
    if let [point, after, passes] = ends[..] {
        testkit::die_at(Point::ALL[point], after == 1, passes as u32);
    }
    let folder = Path::new(&folder);
    let mut said = std::fs::OpenOptions::new();
    let mut said = said.append(true).create(true).open(told(folder)).unwrap();
    let mut say = |what: String| said.write_all(format!("{what}\n").as_bytes()).unwrap();

    let clock = testkit::clock();
    let opening = testkit::opening_in(folder, None, DOMAINS, &clock).unwrap();
    say(format!("opened {}", opening.store.generation().get()));
    let fresh = opening.standing == FileStanding::Fresh;
    let mut opening = if fresh {
        admitted(opening).await
    } else {
        opening
    };
    let store = opening.store.clone();
    let blobs = store.blobs(Arc::new(Unlimited));
    let mine = ids().0;
    let first = 100 * i64::try_from(store.generation().get()).unwrap();
    for number in first..first + NOTES_KEPT {
        say(format!("keeps {number}"));
        let kept = bytes(number);
        let charge = blobs.charge(mine, kept.len() as u64).await.unwrap();
        let staged = blobs.stage(athanor_scope(), &charge, kept).await.unwrap();
        let done = store.write(Lane::Normal, move |tx| {
            let grant = testkit::athanor(tx, mine);
            let rows = tx.athanor(&grant);
            let blob = rows.publish_blob(staged, athanor(number), charge)?;
            let row = [
                ("seq", Value::Integer(number)),
                ("body", Value::Text("kept")),
                ("body_blob", Value::Text(&blob.digest.to_string())),
            ];
            rows.run(ATTACH, row)?;
            // Its consumer keeps a note of its own of it.
            let payload = serde_json::json!({ "note": 10_000 + number });
            rows.emit(changed(&number.to_string(), payload))
        });
        done.await.unwrap();
        say(format!("kept {number}"));
        store.deliver(&Arc::new(Copier)).await.unwrap();
        opening.lease.renew().await.unwrap();
        if number % 3 == 2 {
            let before = number - 1;
            say(format!("drops {before}"));
            let done = store.write(Lane::Normal, move |tx| {
                let grant = testkit::athanor(tx, mine);
                let rows = tx.athanor(&grant);
                rows.run(DROP, seq(before))?;
                rows.release_blob(athanor(before))
            });
            done.await.unwrap();
            say(format!("dropped {before}"));
        }
        store.collect().await.unwrap();
    }
    // The disk fills and is freed, and the journal grows long.
    for free in [0, 4 * MARK] {
        clock.leave_free(free);
        look_at_disk(&store);
    }
    let long = store.write(Lane::Normal, |tx| {
        let (_, thread, person) = ids();
        let seat = testkit::seated(tx, thread, person);
        let long = "x".repeat(5 * 1024 * 1024);
        let offer = [
            ("offer", Value::Integer(tx.now().0 as i64)),
            ("sender", Value::Text(&long)),
            ("recipient", Value::Text("")),
        ];
        tx.shared(&seat).run(OFFER, offer)?;
        tx.shared(&seat).run(WITHDRAW_ALL, ()).map(drop)
    });
    long.await.unwrap();
    opening.lease.release().await.unwrap();
    say("closed".to_owned());
}

/// Runs that process on `folder`.
fn run(folder: &Path, ends: Option<(usize, bool, u32)>) -> Output {
    let ends = ends.map(|(point, after, passes)| format!("{point} {} {passes}", u8::from(after)));
    Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "crash::the_process_that_is_ended", "--nocapture"])
        .env(FOLDER, folder)
        // One number is no place, and ends nothing.
        .env(ENDS, ends.unwrap_or_else(|| "0".to_owned()))
        .output()
        .unwrap()
}

/// What it said, by the word before each number.
fn said(folder: &Path) -> BTreeMap<String, BTreeSet<i64>> {
    let mut said = BTreeMap::<_, BTreeSet<_>>::new();
    for line in std::fs::read_to_string(told(folder))
        .unwrap_or_default()
        .lines()
    {
        if let Some((word, number)) = line.split_once(' ') {
            let numbers = said.entry(word.to_owned()).or_default();
            numbers.insert(number.parse().unwrap());
        }
    }
    said
}

/// Opens the home that `how` it ended, and holds it to what was said of it.
async fn whole(folder: &Folder, how: &str) {
    let mut said = said(folder);
    let mut all = |word: &str| said.remove(word).unwrap_or_default();
    let [opened, keeps, kept, drops, dropped] =
        ["opened", "keeps", "kept", "drops", "dropped"].map(&mut all);

    let clock = testkit::clock();
    let opening = testkit::opening_in(folder, None, DOMAINS, &clock);
    let opening = opening.unwrap_or_else(|why| panic!("{how}: {why:?}"));
    let generation = i64::try_from(opening.store.generation().get()).unwrap();
    assert!(opened.iter().all(|said| *said < generation), "{how}");
    if !opened.is_empty() {
        assert_eq!(opening.standing, FileStanding::Continued, "{how}");
    }
    assert_eq!(opening.store.reserve(), ReserveState::Ok, "{how}");
    let store = &opening.store;
    let blobs = store.blobs(Arc::new(Unlimited));

    // Everything it was told is done is done, and of the one thing it was at
    // either all or nothing.
    let notes = |of: fn(i64) -> bool| {
        let read = store.read(move |tx| notes(&tx.athanor(&testkit::athanor(tx, ids().0))));
        async move {
            let notes = read.await.unwrap().into_iter();
            notes.filter(|number| of(*number)).collect::<BTreeSet<_>>()
        }
    };
    let there = notes(|number| number < 10_000).await;
    let surely: BTreeSet<_> = kept.difference(&drops).copied().collect();
    let maybe: BTreeSet<_> = keeps.difference(&dropped).copied().collect();
    assert!(
        there.is_superset(&surely),
        "{how}: {there:?} lacks of {surely:?}"
    );
    assert!(
        there.is_subset(&maybe),
        "{how}: {there:?} is more than {maybe:?}"
    );

    // Each that was ever there is owed to its consumer once, and is heard of
    // once.
    while store.deliver(&Arc::new(Copier)).await.unwrap() != Delivery::Idle {}
    let heard = notes(|number| number >= 10_000).await;
    let heard: BTreeSet<_> = heard.into_iter().map(|number| number - 10_000).collect();
    assert!(heard.is_superset(&kept) && heard.is_subset(&keeps), "{how}");
    assert!(heard.is_superset(&there), "{how}");

    // Every blob a row refers to is there, and once collected no other is.
    store
        .collect()
        .await
        .unwrap_or_else(|why| panic!("{how}: {why}"));
    let mut files = BTreeSet::new();
    for number in &there {
        let blob = BlobRef {
            scope: athanor_scope(),
            digest: Digest::of(&bytes(*number)),
            size: bytes(*number).len() as u64,
        };
        assert_eq!(blobs.read(&blob).await.unwrap(), bytes(*number), "{how}");
        files.insert(format!("{}/{}", blob.scope, blob.digest.hex()));
    }
    let left: BTreeSet<_> = blobs::files_of(folder).into_iter().collect();
    assert_eq!(left, files, "{how}");
    assert!(!folder.join("reserve.part").exists(), "{how}");
    opening.lease.release().await.unwrap();
    let file = rusqlite::Connection::open(folder.join("home.db")).unwrap();
    let one = |sql: &str| {
        file.query_row(sql, [], |row| row.get::<_, String>(0))
            .unwrap()
    };
    assert_eq!(one("PRAGMA integrity_check"), "ok", "{how}");
    let left = "SELECT count(*) || ' ' || (SELECT held_bytes FROM storage_reserve) FROM blobs \
                WHERE state <> 'live'";
    assert_eq!(one(left), "0 0", "{how}");
}

fn copy(from: &Path, to: &Path) {
    std::fs::create_dir(to).unwrap();
    std::fs::set_permissions(to, from.metadata().unwrap().permissions()).unwrap();
    for file in std::fs::read_dir(from).unwrap() {
        let file = file.unwrap();
        let to = to.join(file.file_name());
        if file.path().is_dir() {
            copy(&file.path(), &to);
        } else {
            std::fs::copy(file.path(), &to).unwrap();
        }
    }
}

/// Each write there is, in a home that is made and in one that was there,
/// the first time it is come to and later.
#[test]
fn a_home_is_whole_wherever_its_process_ends() {
    let mut cases = Vec::new();
    for point in 0..Point::ALL.len() {
        for after in [false, true] {
            for again in [false, true] {
                for passes in [0, 3] {
                    cases.push((point, after, again, passes));
                }
            }
        }
    }
    // One that was there is the same for all of them.
    let served = Folder::new();
    let first = run(&served, None);
    let why = String::from_utf8_lossy(&first.stderr);
    assert!(first.status.success(), "{why}");
    let reached = std::sync::Mutex::new(BTreeSet::new());
    let next = std::sync::atomic::AtomicUsize::new(0);
    std::thread::scope(|scope| {
        // Each waits for the disk more than it works.
        for _ in 0..8 {
            scope.spawn(|| {
                while let Some(case) = cases.get(next.fetch_add(1, Ordering::Relaxed)) {
                    let (point, after, again, passes) = *case;
                    let when = if after { "after" } else { "before" };
                    let how = format!(
                        "{when} {:?}, past {passes}, there already: {again}",
                        Point::ALL[point]
                    );
                    let folder = Folder::new();
                    if again {
                        copy(&served, &folder);
                        std::fs::copy(told(&served), told(&folder)).unwrap();
                    }
                    let ended = run(&folder, Some((point, after, passes)));
                    // It was killed there, or did not come there so often.
                    match ended.status.signal() {
                        Some(9) => {
                            reached.lock().unwrap().insert((point, after));
                        }
                        _ => assert!(
                            ended.status.success(),
                            "{how}: {}",
                            String::from_utf8_lossy(&ended.stderr)
                        ),
                    }
                    let runtime = tokio::runtime::Builder::new_current_thread();
                    let runtime = { runtime }.enable_all().build().unwrap();
                    runtime.block_on(whole(&folder, &how));
                    std::fs::remove_file(told(&folder)).unwrap_or_default();
                }
            });
        }
    });
    std::fs::remove_file(told(&served)).unwrap();
    let reached = reached.into_inner().unwrap();
    for (point, name) in Point::ALL.iter().enumerate() {
        for after in [false, true] {
            assert!(
                reached.contains(&(point, after)),
                "nothing came to {name:?}"
            );
        }
    }
}

/// A change of the folder that goes by no `Point` is one no test ends a
/// process at. So these are written in one place each, which take one.
#[test]
fn nothing_changes_the_folder_but_at_a_point() {
    let source = Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
    let mut found = Vec::new();
    let mut folders = vec![source.clone()];
    while let Some(folder) = folders.pop() {
        for file in std::fs::read_dir(folder).unwrap() {
            let path = file.unwrap().path();
            if path.is_dir() {
                folders.push(path);
                continue;
            }
            let name = path.strip_prefix(&source).unwrap().display().to_string();
            // What a test does by itself is not the home's.
            if !name.ends_with(".rs") || name.starts_with("testkit") || name.ends_with("tests.rs") {
                continue;
            }
            let text = std::fs::read_to_string(&path).unwrap();
            for word in [
                "\"COMMIT\"",
                "wal_checkpoint",
                "fs::write",
                "fs::rename",
                "fs::remove_file",
                "fallocate(",
                "OpenOptions::new",
                "File::create",
                ".set_len(",
            ] {
                found.extend(text.matches(word).map(|_| (name.clone(), word)));
            }
        }
    }
    found.sort_unstable();
    let expected = [
        ("db.rs", "\"COMMIT\""),
        ("db.rs", "wal_checkpoint"),
        // The one that a home's lock and file are made by, empty.
        ("disk.rs", "OpenOptions::new"),
        ("disk.rs", "OpenOptions::new"),
        ("disk.rs", "fallocate("),
        // What a file that could not be put in its place leaves.
        ("disk.rs", "fs::remove_file"),
        ("disk.rs", "fs::remove_file"),
        ("disk.rs", "fs::rename"),
    ];
    assert_eq!(found, expected.map(|(file, word)| (file.to_owned(), word)));
}
