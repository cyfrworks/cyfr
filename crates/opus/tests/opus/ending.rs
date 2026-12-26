// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A process of a home that ends itself with a kill at one of the places its
//! folder is written, and what it leaves there.
//!
//! The process is this test's own program, asked for one test alone: one
//! that does nothing where nobody started it as a process of its own. The
//! folder it is given is a copy, so that each place is come to from the same
//! home.

use std::ops::Deref;
use std::os::unix::process::ExitStatusExt as _;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitStatus, Stdio};
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use arca::testkit::{self, Point};

/// What the process is told by its environment: the home's folder, and the
/// place among `Point::ALL` with how often it goes past.
const FOLDER: &str = "CYFR_TEST_FOLDER";
const ENDS: &str = "CYFR_TEST_ENDS_AT";
/// How long the process has, which is many times what it needs.
const PATIENCE: Duration = Duration::from_secs(20);
/// How many are ended at once. Each waits for the disk more than it works.
const AT_ONCE: usize = 8;

/// A home's folder, which goes with the test however it ends.
pub struct Folder(PathBuf);

impl Folder {
    pub fn new() -> Self {
        static MADE: AtomicU64 = AtomicU64::new(0);
        let nth = MADE.fetch_add(1, Ordering::Relaxed);
        let name = format!("opus-home-{}-{nth}", std::process::id());
        Self(std::env::temp_dir().join(name))
    }
}

impl Deref for Folder {
    type Target = Path;

    fn deref(&self) -> &Path {
        &self.0
    }
}

impl Drop for Folder {
    fn drop(&mut self) {
        // One that nothing was opened in is not there.
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// The home of one such process, and what is said beside it.
pub struct Case(pub Folder);

impl Drop for Case {
    fn drop(&mut self) {
        for beside in [note(&self.0), log(&self.0)] {
            let _ = std::fs::remove_file(beside);
        }
    }
}

/// Where a test and its process write what they tell each other.
fn note(folder: &Path) -> PathBuf {
    folder.with_extension("told")
}

/// What the process printed, for whoever reads why a test failed.
fn log(folder: &Path) -> PathBuf {
    folder.with_extension("log")
}

pub fn says(folder: &Path, what: &str) {
    std::fs::write(note(folder), what).unwrap();
}

pub fn said(folder: &Path) -> String {
    std::fs::read_to_string(note(folder)).unwrap()
}

/// The folder this process was started for, or none where nobody did.
pub fn started_for() -> Option<PathBuf> {
    std::env::var_os(FOLDER).map(PathBuf::from)
}

/// Has this process end where it was told to, from here on.
pub fn ends_there() {
    let ends = std::env::var(ENDS).unwrap();
    let (place, passes) = ends.split_once(' ').unwrap();
    let place: usize = place.parse().unwrap();
    testkit::die_at(Point::ALL[place], true, passes.parse().unwrap());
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

/// Runs the process that is the test `named` on a copy of `made`, which is
/// told `telling`, to its end. It comes by itself: after `point`, once that
/// was gone past `passes` times, or where it is done.
pub fn ended_at(
    made: &Path,
    named: &str,
    telling: &str,
    (point, passes): (Point, u32),
) -> (Case, ExitStatus) {
    let case = Case(Folder::new());
    copy(made, &case.0);
    says(&case.0, telling);
    let place = Point::ALL.iter().position(|it| *it == point).unwrap();
    let mut process = Command::new(std::env::current_exe().unwrap())
        .args(["--exact", named])
        .env(FOLDER, &*case.0)
        .env(ENDS, format!("{place} {passes}"))
        .stdout(std::fs::File::create(log(&case.0)).unwrap())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let began = Instant::now();
    loop {
        if let Some(ended) = process.try_wait().unwrap() {
            let killed = ended.signal() == Some(9);
            assert!(
                killed || ended.success(),
                "after {point:?}, past {passes}: {ended}\n{}",
                std::fs::read_to_string(log(&case.0)).unwrap()
            );
            return (case, ended);
        }
        if began.elapsed() > PATIENCE {
            let _ = process.kill();
            let _ = process.wait();
            panic!("after {point:?}, past {passes}, it does not end");
        }
        std::thread::sleep(Duration::from_millis(2));
    }
}

/// Ends the process at every place there is (`ended_at_each`).
pub fn ended_everywhere(
    made: &Path,
    named: &str,
    telling: &str,
    sees: impl Fn(&Case, Point, &str, bool) + Sync,
) {
    ended_at_each(Point::ALL, made, named, telling, sees);
}

/// Ends the process at each of `places`, the first time it comes to it and
/// every later one, and has `sees` look at what each left: at which place it
/// was, how that is called, and whether it was killed there or was done
/// before.
pub fn ended_at_each(
    places: &[Point],
    made: &Path,
    named: &str,
    telling: &str,
    sees: impl Fn(&Case, Point, &str, bool) + Sync,
) {
    let next = AtomicUsize::new(0);
    std::thread::scope(|scope| {
        for _ in 0..AT_ONCE.min(places.len()) {
            scope.spawn(|| {
                while let Some(point) = places.get(next.fetch_add(1, Ordering::Relaxed)) {
                    for passes in 0.. {
                        let (case, ended) = ended_at(made, named, telling, (*point, passes));
                        let killed = !ended.success();
                        let how = format!("after {point:?}, past {passes}");
                        sees(&case, *point, &how, killed);
                        if !killed {
                            break;
                        }
                    }
                }
            });
        }
    });
}

/// What runs one thread's own work to its end.
pub fn runtime() -> tokio::runtime::Runtime {
    let runtime = tokio::runtime::Builder::new_current_thread();
    { runtime }.enable_all().build().unwrap()
}
