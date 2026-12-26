// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What an acceptance comes to when the home's process ends at any of its
//! writes. V1's "a crash at each step" sets the rows as each crash would
//! leave them; here a process is started that accepts an offer, and ends
//! itself with a kill at one `Point`.
//!
//! It is this test's own program, asked for `the_process_that_accepts`
//! alone. The home is opened again after it, and whatever it had come to is
//! gone on with.

use std::os::unix::process::ExitStatusExt as _;
use std::process::{Command, ExitStatus, Stdio};
use std::time::{Duration, Instant};

use arca::testkit::Point;

use super::*;

/// What the process is told by its environment: the home's folder, and the
/// place among `Point::ALL` with how often it goes past.
const FOLDER: &str = "OPUS_TEST_FOLDER";
const ENDS: &str = "OPUS_TEST_ENDS_AT";

const FILES: [(&str, &str); 2] = [("a.txt", "alpha"), ("b.txt", "the other")];
pub(super) const BYTES: u64 = 14;

/// A home in which two files of the sender's wait for the recipient, let go
/// of so that another process can have it.
async fn offered(folder: &Path) -> String {
    let home = Home::within(folder, testkit::clock()).await;
    for (name, text) in FILES {
        home.writes(home.sender, &format!("data/{name}"), text)
            .await;
    }
    let offer = home.offers(&["data/a.txt", "data/b.txt"]).await;
    home.closes().await;
    offer
}

/// The other process. It does nothing where nobody started it as one.
#[tokio::test]
async fn the_process_that_accepts() {
    let (Some(folder), Some(ends)) = (std::env::var_os(FOLDER), std::env::var_os(ENDS)) else {
        return;
    };
    let ends = ends.into_string().unwrap();
    let ends: Vec<u32> = ends.split(' ').map(|it| it.parse().unwrap()).collect();
    let folder = Path::new(&folder);
    let home = Home::within(folder, testkit::clock()).await;
    let offer = std::fs::read_to_string(told(folder)).unwrap();
    testkit::die_at(Point::ALL[ends[0] as usize], true, ends[1]);
    let taken = home.takes(&offer, "data/inbox/");
    home.ask(home.recipient, "accept", taken).await;
    // It is answered only once all of it is there.
    std::fs::write(told(folder), "accepted").unwrap();
}

/// Where the process is told which offer it is, and says that it is done.
fn told(folder: &Path) -> PathBuf {
    folder.with_extension("told")
}

/// The home of one such process, and what goes with it.
pub(super) struct Case(pub(super) Folder);

impl Drop for Case {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(told(&self.0));
    }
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

/// How long the process has, which is many times what it needs.
const PATIENCE: Duration = Duration::from_secs(60);

/// Runs the process on `folder` to its end, which comes by itself.
fn run(folder: &Path, (point, passes): (usize, u32)) -> ExitStatus {
    let mut process = Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "files::crash::the_process_that_accepts"])
        .env(FOLDER, folder)
        .env(ENDS, format!("{point} {passes}"))
        .stdout(Stdio::null())
        .stderr(Stdio::null())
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

/// How far an acceptance had come.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub(super) enum Came {
    /// The offer is open: nothing of it was kept.
    Nowhere,
    /// The files are the recipient's, and not all in their places.
    Received,
    Landed,
}

/// How many bytes `who` pays for in the home of `folder`, that anything is
/// kept of.
pub(super) fn paid(folder: &Path, who: PersonId) -> u64 {
    let athanor = athanor_of(who);
    let sum = format!(
        "SELECT coalesce(sum(size), 0) FROM blobs \
         WHERE charged_to = '{athanor}' AND state = 'live'"
    );
    testkit::read_by_hand(folder, &sum)[0][0].1.parse().unwrap()
}

/// Goes on with the home as the process left it, and holds it to what it
/// said.
async fn goes_on(folder: &Path, offer: &str, how: &str) -> Came {
    let (me, them) = (
        PersonId::mint(1, numbered(1)),
        PersonId::mint(1, numbered(2)),
    );
    let whole: BTreeMap<_, _> = FILES
        .iter()
        .map(|(name, text)| (format!("data/inbox/{offer}/{name}"), (*text).to_owned()))
        .collect();
    let came = came_to(folder);
    let pays = (paid(folder, me), paid(folder, them));
    let home = Home::within(folder, testkit::clock()).await;
    assert_eq!((home.sender, home.recipient), (me, them));
    let state = home.stands(them).await.pop().unwrap();
    let there = home.everything(them).await;
    assert!(
        there.iter().all(|file| whole.get(file.0) == Some(file.1)),
        "{how}"
    );
    let answered = std::fs::read_to_string(told(folder)).unwrap() == "accepted";
    assert!(!answered || there == whole, "{how}");
    if came == Came::Nowhere {
        // Nothing is theirs, and nobody paid for it. They ask again.
        assert!(state == "offered" && there.is_empty(), "{how}: {state}");
        assert_eq!(pays, (2 * BYTES, 0), "{how}");
        home.ask(them, "accept", home.takes(offer, "data/inbox/"))
            .await;
    } else {
        // It is over for its sender, who may be gone. The sweep comes once
        // whoever accepted it had the time to finish it, and once more.
        assert_eq!((&*state, pays.0), ("accepted", BYTES), "{how}");
        sits(&home.sanctum, home.thread, &[them, home.other]).await;
        for _ in 0..2 {
            home.clock.advance_ms(60_000);
            home.sweeps().await;
        }
    }
    // Each file is there once, in one folder, and is paid for once.
    assert_eq!(home.everything(them).await, whole, "{how}");
    home.sanctum.store().collect().await.unwrap();
    home.closes().await;
    assert_eq!(
        (paid(folder, me), paid(folder, them)),
        (BYTES, BYTES),
        "{how}"
    );
    for (none, what) in [
        (
            "SELECT 1 FROM opus_file_sweeps",
            "the sweep has something to see to",
        ),
        (
            "SELECT 1 FROM opus_file_receipts WHERE state <> 'completed' \
             OR custody IS NOT NULL OR completer IS NOT NULL",
            "a receipt is not completed",
        ),
        (
            "SELECT 1 FROM blobs WHERE state <> 'live' OR scope_id LIKE 'sth\\_%' ESCAPE '\\'",
            "a copy is left",
        ),
    ] {
        assert!(
            testkit::read_by_hand(folder, none).is_empty(),
            "{how}: {what}"
        );
    }
    came
}

/// How far the home in `folder` says the acceptance had come.
fn came_to(folder: &Path) -> Came {
    let states = "SELECT state FROM opus_file_receipts";
    let states = testkit::read_by_hand(folder, states);
    if states.is_empty() {
        Came::Nowhere
    } else if states.iter().any(|row| row[0].1 == "received") {
        Came::Received
    } else {
        Came::Landed
    }
}

/// A home whose acceptance had come as far as `came` when its process ended,
/// and which offer it is.
pub(super) fn left_at(came: Came) -> (Case, String) {
    let runtime = tokio::runtime::Builder::new_current_thread();
    let runtime = { runtime }.enable_all().build().unwrap();
    let made = Case(Folder::new());
    let offer = runtime.block_on(offered(&made.0));
    let write = Point::ALL.iter().position(|it| *it == Point::Write);
    for passes in 0.. {
        let case = Case(Folder::new());
        copy(&made.0, &case.0);
        std::fs::write(told(&case.0), &offer).unwrap();
        let ended = run(&case.0, (write.unwrap(), passes));
        if came_to(&case.0) == came {
            return (case, offer);
        }
        assert_eq!(ended.signal(), Some(9), "it never came to {came:?}");
    }
    unreachable!("it ends by itself")
}

/// The offer is accepted by a process that ends right after each of its
/// writes, the first time it comes to it and every later one.
#[test]
fn an_acceptance_is_finished_from_wherever_its_process_ended() {
    let runtime = || {
        let runtime = tokio::runtime::Builder::new_current_thread();
        { runtime }.enable_all().build().unwrap()
    };
    let made = Case(Folder::new());
    let offer = runtime().block_on(offered(&made.0));
    let came = Mutex::new(Vec::<(Came, Point)>::new());
    let next = std::sync::atomic::AtomicUsize::new(0);
    std::thread::scope(|scope| {
        // Each waits for the disk more than it works.
        for _ in 0..8 {
            scope.spawn(|| {
                while let Some(point) = Point::ALL.get(next.fetch_add(1, Ordering::Relaxed)) {
                    let place = Point::ALL.iter().position(|it| it == point).unwrap();
                    for passes in 0.. {
                        let how = format!("after {point:?}, past {passes}");
                        let case = Case(Folder::new());
                        copy(&made.0, &case.0);
                        std::fs::write(told(&case.0), &offer).unwrap();
                        let ended = run(&case.0, (place, passes));
                        let killed = ended.signal() == Some(9);
                        assert!(killed || ended.success(), "{how}: {ended}");
                        let how_far = runtime().block_on(goes_on(&case.0, &offer, &how));
                        if !killed {
                            assert_eq!(how_far, Came::Landed, "{how}");
                            break;
                        }
                        came.lock().unwrap().push((how_far, *point));
                    }
                }
            });
        }
    });
    // It was ended before the files were anybody's, on their way and once
    // they were there: at each kind of write there is between.
    let came = came.into_inner().unwrap();
    for at in [
        (Came::Nowhere, Point::Charge),
        (Came::Nowhere, Point::ObjectMade),
        (Came::Received, Point::Write),
        (Came::Received, Point::Stage),
        (Came::Received, Point::Staged),
        (Came::Landed, Point::Write),
    ] {
        assert!(came.contains(&at), "{at:?} is not among {came:?}");
    }
}

/// V1: "under a stale owner the acceptance is refused :not_owner, nothing
/// copied".
#[tokio::test]
async fn a_home_that_is_another_process_s_by_now_accepts_nothing() {
    let folder = Folder::new();
    let clock = testkit::clock();
    let old = Home::within(&folder, clock.clone()).await;
    old.writes(old.sender, "data/a", "x").await;
    let offer = old.offers(&["data/a"]).await;
    // It answers nobody for so long that another takes the home.
    clock.pass_ms(60_000);
    let new = Home::within(&folder, clock).await;
    let taken = old.takes(&offer, "data/inbox/");
    let refused = old.refused(old.recipient, "accept", taken).await;
    assert_eq!(refused, "home_not_owned");
    old.sweeps().await;
    assert_eq!(new.stands(new.recipient).await, ["offered"]);
    assert_eq!(new.used(new.recipient).await, 0);
    new.ask(new.recipient, "accept", new.takes(&offer, "data/inbox/"))
        .await;
    let at = format!("data/inbox/{offer}/a");
    assert_eq!(new.text(new.recipient, &at).await.as_deref(), Some("x"));
    drop(old);
    new.closes().await;
}
