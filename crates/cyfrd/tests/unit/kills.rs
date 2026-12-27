// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a home comes to when its process ends at any of its writes, as it
//! opens and as it closes.
//!
//! This test's own program is started again as one that serves a home
//! (`the_home_that_is_killed`), and ends itself with a kill at one `Point`.
//! Of a home that was put back from a snapshot, and says so, the authority the
//! snapshot carried is suspended once, whenever that process ended, and nobody
//! was let in before it was. A release goes on from where its last start came
//! to.

use std::collections::{BTreeMap, BTreeSet};
use std::os::unix::fs::{DirBuilderExt as _, PermissionsExt as _};
use std::os::unix::process::ExitStatusExt as _;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitStatus, Stdio};
use std::sync::Mutex;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use arca::Store;
use arca::testkit::{Point, die_at, note_changes};
use prima::HomeId;
use prima::testkit::own_vectors;
use rustix::process::{Signal, getpid, kill_process};
use sanctum::Foundation;
use serde_json::json;

use crate::opening::DOMAINS;

#[path = "../cyfrd/teller.rs"]
#[expect(dead_code, reason = "each program's tests use a part of it")]
#[expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]
mod teller;

use teller::{Does, HOME, Teller, WITHIN};

/// What the process is told by its environment: the home's place, and either
/// the change it ends at, whether after it, and how many times it goes past
/// that, or nothing, to write down each change it makes.
const PLACE: &str = "CYFRD_TEST_PLACE";
const ENDS: &str = "CYFRD_TEST_ENDS_AT";

/// One home's folders, gone when this is.
struct Place(PathBuf);

impl Place {
    fn new() -> Self {
        static MADE: AtomicUsize = AtomicUsize::new(0);
        let nth = MADE.fetch_add(1, Ordering::Relaxed);
        let name = format!("cyfrd-kills-{}-{nth}", std::process::id());
        let place = Self(std::env::temp_dir().join(name));
        for folder in ["", "home", "run"] {
            folder_at(&place.0.join(folder));
        }
        place
    }

    fn at(&self, name: &str) -> PathBuf {
        self.0.join(name)
    }

    /// Describes the home here, with `more`.
    fn describes(&self, more: &[(&str, &Path)]) {
        let mut whole = json!({
            "version": 1,
            "home_id": HOME,
            "folder": self.at("home"),
            "teller": self.at("run/teller.sock"),
            "directory": "http://127.0.0.1:1",
            "listeners": {
                "home": { "socket": self.at("run/http.sock"), "hosts": ["home.example"] },
            },
        });
        for (name, value) in more {
            whole[*name] = json!(value);
        }
        let path = self.at("home.json");
        std::fs::write(&path, whole.to_string()).unwrap();
        let own = std::fs::Permissions::from_mode(0o400);
        std::fs::set_permissions(&path, own).unwrap();
    }

    /// What `sql` answers of the home's file, the first of it.
    fn says(&self, sql: &str) -> String {
        let rows = arca::testkit::read_by_hand(&self.at("home"), sql);
        rows[0][0].1.clone()
    }
}

impl Drop for Place {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn folder_at(path: &Path) {
    let made = std::fs::DirBuilder::new().mode(0o700).create(path);
    made.unwrap();
}

/// The other process: it serves the home of its place, and tells itself to
/// stop once it lets people in. It does nothing where nobody started it so.
#[test]
fn the_home_that_is_killed() {
    let Some(place) = std::env::var_os(PLACE) else {
        return;
    };
    let place = PathBuf::from(place);
    match std::env::var(ENDS) {
        Ok(ends) => {
            let ends: Vec<usize> = ends.split(' ').map(|it| it.parse().unwrap()).collect();
            die_at(Point::ALL[ends[0]], ends[1] == 1, ends[2] as u32);
        }
        Err(_) => {
            let changes = place.join("changes");
            note_changes(std::fs::File::create(changes).unwrap());
        }
    }
    let there = place.join("run/http.sock");
    #[expect(
        clippy::disallowed_methods,
        reason = "a test starts work of its own, under no home's scope"
    )]
    std::thread::spawn(move || {
        while std::os::unix::net::UnixStream::connect(&there).is_err() {
            std::thread::sleep(Duration::from_millis(2));
        }
        kill_process(getpid(), Signal::TERM).unwrap();
    });
    let served = crate::serve::serve(place.join("home.json").to_str().unwrap());
    served.unwrap_or_else(|why| panic!("{why}"));
}

/// Runs that process on the home of `place` to its end.
fn run(place: &Place, ends: Option<(usize, bool, usize)>) -> ExitStatus {
    let mut runs = Command::new(std::env::current_exe().unwrap());
    let ends = ends.map(|(point, after, passes)| format!("{point} {} {passes}", u8::from(after)));
    runs.args(["--exact", "kills::the_home_that_is_killed", "--nocapture"])
        .env(PLACE, &place.0)
        .envs(ends.map(|ends| (ENDS, ends)))
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(std::fs::File::create(place.at("wrong")).unwrap());
    let mut process = runs.spawn().unwrap();
    let began = Instant::now();
    loop {
        if let Some(ended) = process.try_wait().unwrap() {
            return ended;
        }
        if began.elapsed() > WITHIN {
            let _ = process.kill();
            let _ = process.wait();
            panic!("it does not end");
        }
        std::thread::sleep(Duration::from_millis(2));
    }
}

fn wrong(place: &Place) -> String {
    std::fs::read_to_string(place.at("wrong")).unwrap_or_default()
}

fn copy(from: &Path, to: &Path) {
    for file in std::fs::read_dir(from).unwrap() {
        let (file, to) = (file.unwrap(), to.to_owned());
        let to = to.join(file.file_name());
        if file.path().is_dir() {
            folder_at(&to);
            copy(&file.path(), &to);
        } else {
            std::fs::copy(file.path(), &to).unwrap();
        }
    }
}

/// A home that was served, closed and put back, and which restore that is.
fn restored() -> (Place, String) {
    let place = Place::new();
    place.describes(&[]);
    let _teller = Teller::new(&place.at("run/teller.sock"), Does::Greet);
    assert!(run(&place, None).success(), "{}", wrong(&place));
    let home = HomeId::parse(HOME).unwrap();
    let restore = Store::declare_restore(&place.at("home"), home, DOMAINS).unwrap();
    (place, restore.to_string())
}

/// Kills a home put back as `from` was at `ends`, and holds what the next
/// opening makes of it to what it is to be. It says whether it was killed.
fn killed(from: &Place, restore: &str, ends: (usize, bool, usize)) -> bool {
    let place = Place::new();
    place.describes(&[]);
    copy(&from.at("home"), &place.at("home"));
    let teller = Teller::new(&place.at("run/teller.sock"), Does::Greet);
    let (point, after, passes) = ends;
    let when = if after { "after" } else { "before" };
    let how = format!("{when} {:?}, past {passes}", Point::ALL[point]);
    let ended = run(&place, Some(ends));
    let is_killed = ended.signal() == Some(9);
    assert!(is_killed || ended.success(), "{how}: {}", wrong(&place));

    let done = || place.says("SELECT restore_marker FROM server_meta") == "NULL";
    // Nobody was let in while the restore stood.
    let let_in = place.at("run/http.sock").exists();
    assert!(done() || !let_in, "{how}: it let people in");
    // Each opening is after the last that the teller was told of.
    let generation = || -> u64 { place.says("SELECT generation FROM leases").parse().unwrap() };
    let told = teller.openings.lock().unwrap().last().copied();
    let held = generation();
    assert!(
        told.is_none_or(|told| told.generation.get() <= held),
        "{how}"
    );

    let again = run(&place, None);
    assert!(again.success(), "{how}, and then: {}", wrong(&place));
    assert!(done(), "{how}");
    assert_eq!(generation(), held + 1, "{how}");
    let last = place.says("SELECT last_restore_id FROM server_meta");
    assert_eq!(last, restore, "{how}");
    // Once, whoever did it: each time it is done the home counts one.
    let count = place.says("SELECT authority_rev FROM server_meta");
    assert_eq!(count, "1", "{how}");
    let home = HomeId::parse(HOME).unwrap();
    let whole = Store::check(&place.at("home"), home, DOMAINS);
    assert_eq!(whole, Ok(()), "{how}");
    is_killed
}

#[test]
fn a_home_opens_whole_wherever_its_last_opening_or_its_close_was_killed() {
    let (from, restore) = restored();
    // Which changes one makes that nobody kills, and how often each.
    let whole = Place::new();
    whole.describes(&[]);
    copy(&from.at("home"), &whole.at("home"));
    {
        let _teller = Teller::new(&whole.at("run/teller.sock"), Does::Greet);
        assert!(run(&whole, None).success(), "{}", wrong(&whole));
    }
    let mut made = BTreeMap::<usize, usize>::new();
    for line in std::fs::read_to_string(whole.at("changes"))
        .unwrap()
        .lines()
    {
        *made.entry(line.parse().unwrap()).or_default() += 1;
    }
    let mut cases = Vec::new();
    for (point, times) in &made {
        // The first, the last, and those next to them.
        let passes = BTreeSet::from([0, 1, times.saturating_sub(2), times - 1]);
        for passes in passes.into_iter().filter(|passes| passes < times) {
            cases.extend([false, true].map(|after| (*point, after, passes)));
        }
    }
    let (next, reached) = (AtomicUsize::new(0), Mutex::new(BTreeSet::new()));
    std::thread::scope(|scope| {
        // Each waits for the disk more than it works.
        for _ in 0..8 {
            scope.spawn(|| {
                while let Some(case) = cases.get(next.fetch_add(1, Ordering::Relaxed)) {
                    if killed(&from, &restore, *case) {
                        reached.lock().unwrap().insert((case.0, case.1));
                    }
                }
            });
        }
    });
    let reached = reached.into_inner().unwrap();
    // The lease that is taken, what a migration or an index changes, the
    // restore and all that settles, and the lease that is let go of.
    for point in [Point::Take, Point::Prepare, Point::Write, Point::Lease] {
        let nth = Point::ALL.iter().position(|it| *it == point).unwrap();
        for after in [false, true] {
            assert!(reached.contains(&(nth, after)), "nothing came to {point:?}");
        }
    }
    // What it ends with is no exit of its own.
    let unlisted = own_vectors("host_control");
    assert_eq!(unlisted.section("exits_unlisted")["signal"], "back_off");
}

/// Lets `many` people into the home of `place`, each with an athanor that has
/// nothing of a release.
async fn peopled(place: &Place, many: u8) {
    use sanctum::testing::{Parts, resident};
    let home = HomeId::parse(HOME).unwrap();
    let opening = Store::open(&place.at("home"), home, None, DOMAINS).await;
    let opening = opening.unwrap();
    let sanctum = Foundation::new(opening.store, opening.cap).open(Parts::default().ports());
    for nth in 1..=many {
        resident(&sanctum, prima::PersonId::mint(1, [nth; 10])).await;
    }
    drop(sanctum);
    opening.lease.release().await.unwrap();
}

/// How many rows `of` has.
fn rows(place: &Place, of: &str) -> usize {
    place
        .says(&format!("SELECT count(*) FROM {of}"))
        .parse()
        .unwrap()
}

/// Each start brings what a release ships to some of a home's athanors, and is
/// killed before all have it, as whoever starts one that is long in opening
/// does (`cyfr-hostd`, once its time is up). The next goes on from there: in
/// the end everybody has the whole of it, and people are let in then and no
/// earlier. What a start has time for is so many files on the disk, whatever
/// the disk is: one that began anew would never come further than the first.
#[tokio::test]
async fn a_release_reaches_everybody_though_each_start_is_killed_before_it_has() {
    const MANY: u8 = 12;
    // Two athanors' entries, and some of a third's.
    const FILES: usize = 2 * compendium::SHIPPED.len() + 5;
    let (place, seed) = (Place::new(), Place::new());
    let shipped = crate::opening::tests::releases(&seed.0, &[]);
    // An athanor has the whole of what is told of Aqua or none of it, so that
    // is to be less than a start has time for: of its scroll, three skills.
    for skill in std::fs::read_dir(shipped.join("aqua/scrolls/cyfr/skills")).unwrap() {
        let skill = skill.unwrap();
        let kept = ["builder", "packs", "planner"];
        if !kept.iter().any(|it| skill.file_name() == **it) {
            std::fs::remove_dir_all(skill.path()).unwrap();
        }
    }
    place.describes(&[("seed", &shipped)]);
    peopled(&place, MANY).await;
    let _teller = Teller::new(&place.at("run/teller.sock"), Does::Greet);
    let made = Point::ALL.iter().position(|it| *it == Point::ObjectMade);
    // How much of each everybody has by now.
    let brought = || ["compendium_versions", "aqua_crew_revisions"].map(|of| rows(&place, of));
    let mut before = brought();
    assert_eq!(before, [0, 0]);
    let mut kills = 0;
    loop {
        let ended = run(&place, Some((made.unwrap(), true, FILES - 1)));
        let now = brought();
        if ended.success() {
            break;
        }
        assert_eq!(ended.signal(), Some(9), "{}", wrong(&place));
        let let_in = place.at("run/http.sock").exists();
        assert!(!let_in, "it let people in with {now:?}");
        assert!(now > before, "start {kills} brought nothing: {now:?}");
        (before, kills) = (now, kills + 1);
    }
    assert!(kills > 5, "{kills}");
    // Each has as much as any other, and nobody was given up on.
    assert_eq!(brought()[0], usize::from(MANY) * compendium::SHIPPED.len());
    for of in ["compendium_versions", "aqua_crew_revisions"] {
        let each = format!(
            "SELECT count(DISTINCT many) || ' ' || count(*) FROM
                (SELECT count(*) AS many FROM {of} GROUP BY athanor_id)"
        );
        assert_eq!(place.says(&each), format!("1 {MANY}"), "{of}");
    }
    assert_eq!(
        ["compendium_parked", "aqua_parked"].map(|of| rows(&place, of)),
        [0, 0]
    );
    let home = HomeId::parse(HOME).unwrap();
    assert_eq!(Store::check(&place.at("home"), home, DOMAINS), Ok(()));
}
