// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A process of a home that ends itself with a kill at one of the places its
//! folder is written, and what it leaves there.
//!
//! The process is this test's own program, asked for one test alone: one
//! that does nothing where nobody started it as a process of its own. The
//! folder it is given is a copy, so that each place is come to from the same
//! home. It writes down each change it makes of the folder. Those of one that
//! came to its own end are the places there are to end the others at.

use std::fs::{self, File, Permissions};
use std::ops::Deref;
use std::os::unix::process::ExitStatusExt as _;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use arca::testkit::{self, Point};

/// What the process is told by its environment: the home's folder, and the
/// place among `Point::ALL` with how often it goes past, unless it comes to
/// its own end.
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
        let _ = fs::remove_dir_all(&self.0);
    }
}

/// What a home's folder holds, for as many homes as are made of it.
pub struct Kept {
    allows: Permissions,
    holds: Holds,
}

enum Holds {
    Bytes(Vec<u8>),
    Entries(Vec<(std::ffi::OsString, Kept)>),
}

impl Kept {
    pub fn of(path: &Path) -> Self {
        let about = fs::metadata(path).unwrap();
        let holds = if about.is_dir() {
            let entries = fs::read_dir(path).unwrap().map(|entry| {
                let entry = entry.unwrap();
                (entry.file_name(), Self::of(&entry.path()))
            });
            Holds::Entries(entries.collect())
        } else {
            Holds::Bytes(fs::read(path).unwrap())
        };
        Self {
            allows: about.permissions(),
            holds,
        }
    }

    fn put_at(&self, path: &Path) {
        match &self.holds {
            Holds::Bytes(bytes) => fs::write(path, bytes).unwrap(),
            Holds::Entries(entries) => {
                fs::create_dir(path).unwrap();
                for (name, entry) in entries {
                    entry.put_at(&path.join(name));
                }
            }
        }
        fs::set_permissions(path, self.allows.clone()).unwrap();
    }

    /// Another home that is as this one was.
    pub fn again(&self) -> Case {
        let case = Case(Folder::new());
        self.put_at(&case.0);
        case
    }
}

/// The home of one such process, and what is said beside it.
pub struct Case(pub Folder);

impl Drop for Case {
    fn drop(&mut self) {
        for beside in [note(&self.0), changes(&self.0), log(&self.0)] {
            let _ = fs::remove_file(beside);
        }
    }
}

/// Where a test and its process write what they tell each other.
fn note(folder: &Path) -> PathBuf {
    folder.with_extension("told")
}

/// Where the process writes down each change it makes of its folder.
fn changes(folder: &Path) -> PathBuf {
    folder.with_extension("changes")
}

/// What the process printed, for whoever reads why a test failed.
fn log(folder: &Path) -> PathBuf {
    folder.with_extension("log")
}

pub fn says(folder: &Path, what: &str) {
    fs::write(note(folder), what).unwrap();
}

pub fn said(folder: &Path) -> String {
    fs::read_to_string(note(folder)).unwrap()
}

/// The folder this process was started for, or none where nobody did.
pub fn started_for() -> Option<PathBuf> {
    std::env::var_os(FOLDER).map(PathBuf::from)
}

/// Has this process end where it was told to, from here on, and write down
/// what it changes until then.
pub fn ends_there() {
    let changes = changes(&started_for().unwrap());
    testkit::note_changes(File::create(changes).unwrap());
    if let Ok(ends) = std::env::var(ENDS) {
        let (place, passes) = ends.split_once(' ').unwrap();
        let place: usize = place.parse().unwrap();
        testkit::die_at(Point::ALL[place], true, passes.parse().unwrap());
    }
}

/// A place for a process to end at: right after this change of its folder,
/// once it made so many of the kind before.
pub type Place = (Point, u32);

/// What one process came to.
pub struct Ended {
    pub case: Case,
    /// Where it was ended. None came to its own end.
    pub at: Option<Place>,
}

impl Ended {
    /// Every place there was to end it at, in the order it came to them.
    pub fn places(&self) -> Vec<Place> {
        let made = fs::read_to_string(changes(&self.case.0)).unwrap();
        let mut passed = vec![0; Point::ALL.len()];
        let places = made.lines().map(|line| {
            let place: usize = line.parse().unwrap();
            passed[place] += 1;
            (Point::ALL[place], passed[place] - 1)
        });
        places.collect()
    }

    /// How that is called in what a failed test says.
    pub fn how(&self) -> String {
        match self.at {
            Some((point, passes)) => format!("after {point:?}, past {passes}"),
            None => "once it was done".to_owned(),
        }
    }
}

/// Runs the process that is the test `named` on a copy of `made`, which is
/// told `telling`, until it ends at `place` or comes to its own end.
pub fn ended_at(made: &Path, named: &str, telling: &str, place: Option<Place>) -> Ended {
    let mut ended = Ended {
        case: Kept::of(made).again(),
        at: place,
    };
    let folder = &ended.case.0;
    says(folder, telling);
    let mut process = Command::new(std::env::current_exe().unwrap());
    process.args(["--exact", named]).env(FOLDER, &**folder);
    if let Some((point, passes)) = place {
        let place = Point::ALL.iter().position(|it| *it == point).unwrap();
        process.env(ENDS, format!("{place} {passes}"));
    }
    process.stdout(File::create(log(folder)).unwrap());
    let mut process = process.stderr(Stdio::null()).spawn().unwrap();
    let began = Instant::now();
    loop {
        if let Some(status) = process.try_wait().unwrap() {
            let killed = place.is_some() && status.signal() == Some(9);
            assert!(
                killed || status.success(),
                "{}: {status}\n{}",
                ended.how(),
                fs::read_to_string(log(folder)).unwrap()
            );
            ended.at = place.filter(|_| killed);
            return ended;
        }
        if began.elapsed() > PATIENCE {
            let _ = process.kill();
            let _ = process.wait();
            panic!("{}: it does not end", ended.how());
        }
        std::thread::sleep(Duration::from_millis(2));
    }
}

/// Has `f` see to each of `all`, some of them at once.
pub fn each_of<T: Sync>(all: &[T], f: impl Fn(&T) + Sync) {
    let next = AtomicUsize::new(0);
    std::thread::scope(|scope| {
        for _ in 0..AT_ONCE.min(all.len()) {
            scope.spawn(|| {
                while let Some(one) = all.get(next.fetch_add(1, Ordering::Relaxed)) {
                    f(one);
                }
            });
        }
    });
}

/// Lets the process come to its own end, and ends another at every place that
/// one went past. `sees` looks at what each left.
pub fn ended_everywhere(made: &Path, named: &str, telling: &str, sees: impl Fn(&Ended) + Sync) {
    let done = ended_at(made, named, telling, None);
    let places = done.places();
    assert!(!places.is_empty(), "it changed nothing");
    let all: Vec<_> = places.into_iter().map(Some).chain([None]).collect();
    each_of(&all, |place| match place {
        Some(_) => sees(&ended_at(made, named, telling, *place)),
        None => sees(&done),
    });
}

/// What runs one thread's own work to its end.
pub fn runtime() -> tokio::runtime::Runtime {
    let runtime = tokio::runtime::Builder::new_current_thread();
    { runtime }.enable_all().build().unwrap()
}
