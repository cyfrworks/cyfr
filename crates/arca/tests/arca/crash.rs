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
use std::process::{Command, ExitStatus};
use std::sync::Arc;
use std::time::{Duration, Instant};

use arca::testkit::{MARK, Point, look_at_disk};
use arca::{
    BlobRef, Delivery, FileStanding, HolderId, Quota, RECORDS_KEPT, ReserveState, StorageCeiling,
};
use prima::digest::Digest;
use prima::limits::CapacityCeiling;
use prima::task::BoxFuture;

use super::*;

pub(crate) struct Unlimited;

impl Quota for Unlimited {
    fn ceiling(&self, _payer: AthanorId) -> BoxFuture<'_, Result<StorageCeiling, Refusal>> {
        Box::pin(async { Ok(CapacityCeiling::Unlimited.into()) })
    }
}

/// What the process is told by its environment: the home's folder, and the
/// place among `Point::ALL`, whether after, and how many times it goes past.
pub(crate) const ENDS: &str = "ARCA_TEST_ENDS_AT";
pub(crate) const FOLDER: &str = "ARCA_TEST_FOLDER";

/// The changes that are of a home alone that is had back from object storage
/// (`a_home_that_is_kept_elsewhere_too_is_whole_wherever_its_process_ends`).
const OF_ONE_PULLED: [Point; 2] = [Point::PulledSome, Point::Pulled];

/// How many notes it keeps. Each third one lets go of the one before it.
const NOTES_KEPT: i64 = 5;

/// Two notes hold the same bytes.
fn bytes(number: i64) -> Vec<u8> {
    format!("the bytes of {}", number % 4).into_bytes()
}

/// Where the process says what it was told is done, and what went wrong.
pub(crate) fn told(folder: &Path) -> std::path::PathBuf {
    folder.with_extension("told")
}

pub(crate) fn wrong(folder: &Path) -> std::path::PathBuf {
    folder.with_extension("wrong")
}

/// A home of such a process, and what it said. Both are gone with this,
/// however the test ends.
pub(crate) struct Case(pub(crate) Folder);

impl std::ops::Deref for Case {
    type Target = Folder;

    fn deref(&self) -> &Folder {
        &self.0
    }
}

impl Drop for Case {
    fn drop(&mut self) {
        for said in [told(&self.0), wrong(&self.0)] {
            let _ = std::fs::remove_file(said);
        }
    }
}

fn name(number: i64) -> String {
    format!("note-{number}")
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
    // Nothing the home makes counts on what this would take away. SQLite's
    // files are made here too.
    rustix::process::umask(rustix::fs::Mode::empty());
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
            let blob = rows.publish_blob(staged, HolderId(name(number)), charge)?;
            let row = [
                ("seq", Value::Integer(number)),
                ("body", Value::Text("kept")),
                ("body_blob", Value::Text(&blob.digest.to_string())),
                ("holder", Value::Text(&name(number))),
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
                rows.release_blob(HolderId(name(before)))
            });
            done.await.unwrap();
            say(format!("dropped {before}"));
        }
        store.collect().await.unwrap();
    }
    // Another scope has a blob for a while.
    let charge = blobs.charge(other(), 5).await.unwrap();
    let staged = blobs.stage(ScopeId::Athanor(other()), &charge, b"brief".to_vec());
    drop(staged.await.unwrap());
    store.collect().await.unwrap();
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
    // The journal is folded once that has answered, before the last of these.
    for _ in 0..3 {
        let next = store.write(Lane::Normal, |_| Ok::<_, StoreError>(()));
        next.await.unwrap();
    }
    // The records are old, and it is time to delete them again.
    clock.advance_ms(RECORDS_KEPT.as_millis() as u64);
    for _ in 0..12 {
        clock.pass_ms(5_000);
        opening.lease.renew().await.unwrap();
    }
    // It stops answering, and another takes the home while it is alive. Its
    // writer may be at the old records just now, which it deletes once the
    // renewal has answered: whoever opens is told that the home is held then.
    clock.pass_ms(15_000);
    let next = loop {
        match testkit::opening_in(folder, None, DOMAINS, &clock) {
            Ok(next) => break next,
            Err(why) => assert_eq!(why, arca::OpenError::Held),
        }
    };
    say(format!("opened {}", next.store.generation().get()));
    next.lease.release().await.unwrap();
    drop(opening);
    // It is put back from a snapshot, and whoever does that says so.
    say("declares 1".to_owned());
    testkit::declare_restore_in(folder, DOMAINS, &clock).unwrap();
    say("declared 1".to_owned());
}

/// How long that process has, which is many times what it needs.
const PATIENCE: Duration = Duration::from_secs(60);

/// Runs that process on `folder` to its end, which comes by itself.
fn run(folder: &Path, ends: Option<(usize, bool, u32)>) -> ExitStatus {
    run_as("crash::the_process_that_is_ended", folder, ends, None)
}

/// The same of the test `name`, with one more thing for it to know.
pub(crate) fn run_as(
    name: &str,
    folder: &Path,
    ends: Option<(usize, bool, u32)>,
    more: Option<(&str, &Path)>,
) -> ExitStatus {
    let ends = ends.map(|(point, after, passes)| format!("{point} {} {passes}", u8::from(after)));
    let wrong = std::fs::File::create(wrong(folder)).unwrap();
    let mut process = Command::new(std::env::current_exe().unwrap())
        .args(["--exact", name, "--nocapture"])
        .env(FOLDER, folder)
        .envs(more)
        // One number is no place, and ends nothing.
        .env(ENDS, ends.unwrap_or_else(|| "0".to_owned()))
        .stdout(std::process::Stdio::null())
        .stderr(wrong)
        .spawn()
        .unwrap();
    let began = Instant::now();
    loop {
        if let Some(ended) = process.try_wait().unwrap() {
            return ended;
        }
        if began.elapsed() > PATIENCE {
            let _ = process.kill();
            let _ = process.wait();
            panic!("{} does not end", folder.display());
        }
        std::thread::sleep(Duration::from_millis(2));
    }
}

/// What it said, by the word before each number.
pub(crate) fn said(folder: &Path) -> BTreeMap<String, BTreeSet<i64>> {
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

fn kept_as(number: i64) -> BlobRef {
    BlobRef {
        scope: athanor_scope(),
        digest: Digest::of(&bytes(number)),
        size: bytes(number).len() as u64,
    }
}

/// Opens the home that `how` it ended, and holds it to what was said of it.
async fn whole(folder: &Folder, how: &str) {
    let mut said = said(folder);
    let mut all = |word: &str| said.remove(word).unwrap_or_default();
    let [opened, keeps, kept, drops, dropped] =
        ["opened", "keeps", "kept", "drops", "dropped"].map(&mut all);
    let [declares, declared] = ["declares", "declared"].map(|word| !all(word).is_empty());

    let clock = testkit::clock();
    let opening = testkit::opening_in(folder, None, DOMAINS, &clock);
    let opening = opening.unwrap_or_else(|why| panic!("{how}: {why:?}"));
    let generation = i64::try_from(opening.store.generation().get()).unwrap();
    assert!(opened.iter().all(|said| *said < generation), "{how}");
    let is_restored = matches!(opening.standing, FileStanding::RestoreDeclared(_));
    assert!(is_restored || !declared, "{how}");
    assert!(declares || !is_restored, "{how}");
    if !opened.is_empty() && !is_restored {
        assert_eq!(opening.standing, FileStanding::Continued, "{how}");
    }
    assert_eq!(opening.store.reserve(), ReserveState::Ok, "{how}");
    let store = &opening.store;
    let blobs = store.blobs(Arc::new(Unlimited));

    // Whatever it was at, what it staged is a blob or is none, and no broken
    // one: before the collector came as well.
    for number in 0..4 {
        let blob = kept_as(number);
        match blobs.read(&blob).await {
            Ok(read) => assert_eq!(read, bytes(number), "{how}"),
            Err(why) => assert_eq!(why.class, prima::Class::NotFound, "{how}: {why:?}"),
        }
    }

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
        let blob = kept_as(*number);
        assert_eq!(blobs.read(&blob).await.unwrap(), bytes(*number), "{how}");
        files.insert(format!("{}/{}", blob.scope, blob.digest.hex()));
    }
    let left: BTreeSet<_> = blobs::files_of(folder).into_iter().collect();
    assert_eq!(left, files, "{how}");
    let left = std::fs::read_dir(&**folder).unwrap();
    let left = left.map(|file| file.unwrap().file_name().into_string().unwrap());
    assert!(
        !left.into_iter().any(|name| name.contains(".part")),
        "{how}"
    );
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
    let points = (0..Point::ALL.len()).filter(|at| !OF_ONE_PULLED.contains(&Point::ALL[*at]));
    for point in points.clone() {
        for after in [false, true] {
            for again in [false, true] {
                for passes in [0, 3] {
                    cases.push((point, after, again, passes));
                }
            }
        }
    }
    let why = |case: &Case| std::fs::read_to_string(wrong(case)).unwrap_or_default();
    // One that was there is the same for all of them. What others were making
    // when they ended is in it, each thing there is.
    let served = Case(Folder::new());
    assert!(run(&served, None).success(), "{}", why(&served));
    for half in [
        "reserve.part.act_gone",
        "lock.part",
        "blobs/staging/act_gone.1",
    ] {
        written(&served.join(half), "half");
    }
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
                    let folder = Case(Folder::new());
                    if again {
                        copy(&served, &folder);
                        std::fs::copy(told(&served), told(&folder)).unwrap();
                    }
                    let ended = run(&folder, Some((point, after, passes)));
                    // It was killed there, or did not come there so often.
                    match ended.signal() {
                        Some(9) => {
                            reached.lock().unwrap().insert((point, after));
                        }
                        _ => assert!(ended.success(), "{how}: {}", why(&folder)),
                    }
                    let runtime = tokio::runtime::Builder::new_current_thread();
                    let runtime = { runtime }.enable_all().build().unwrap();
                    runtime.block_on(whole(&folder, &how));
                }
            });
        }
    });
    let reached = reached.into_inner().unwrap();
    for point in points {
        for after in [false, true] {
            assert!(
                reached.contains(&(point, after)),
                "nothing came to {:?}",
                Point::ALL[point]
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
            let text = text.split("\n#[cfg(test)]").next().unwrap_or_default();
            let text = text.split("\n#[cfg(all(test").next().unwrap_or_default();
            for word in [
                "\"COMMIT\"",
                "wal_checkpoint",
                "fs::write",
                "rename",
                "remove_file",
                "remove_dir",
                "create_dir",
                "DirBuilder::new",
                "hard_link",
                "symlink(",
                "fs::copy",
                "set_permissions",
                "fallocate(",
                "OpenOptions::new",
                "File::create",
                "set_len",
                "unlink",
                "ftruncate",
                "rustix::fs::",
            ] {
                found.extend(text.matches(word).map(|_| (name.clone(), word)));
            }
        }
    }
    found.sort_unstable();
    let expected = [
        ("db.rs", "\"COMMIT\""),
        ("db.rs", "wal_checkpoint"),
        ("disk.rs", "DirBuilder::new"),
        // One makes a file empty, and one writes a whole one.
        ("disk.rs", "OpenOptions::new"),
        ("disk.rs", "OpenOptions::new"),
        ("disk.rs", "fallocate("),
        ("disk.rs", "remove_dir"),
        ("disk.rs", "remove_file"),
        ("disk.rs", "rename"),
        // It names two of these, and asks how much of the disk is free.
        ("disk.rs", "rustix::fs::"),
        ("disk.rs", "set_len"),
        // Of a folder and of a file, each as it is made.
        ("disk.rs", "set_permissions"),
        ("disk.rs", "set_permissions"),
        ("store.rs", "rustix::fs::"),
    ];
    assert_eq!(found, expected.map(|(file, word)| (file.to_owned(), word)));
}
