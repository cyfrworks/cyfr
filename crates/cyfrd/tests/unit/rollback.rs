// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What becomes of a home whose files were put back without saying so: every
//! row of the table in `architecture/modules/arca.md` §4.8, for a home that
//! somebody hosts and for one whose teller is its witness, and those among them
//! that nobody can see.
//!
//! The home is opened as `cyfrd` opens it, over the sockets it is told of. The
//! hosted one's witness is a test's, and the other's is `cyfr-teller` itself,
//! as a user of its own.

use std::collections::BTreeMap;
use std::os::unix::fs::{DirBuilderExt as _, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicUsize, Ordering};

use arca::LeaseKeeper;
use prima::{Mark, PersonId};
use sanctum::testing::{self, lodger};
use tokio::sync::oneshot;
use tokio::task::JoinHandle;

use super::*;
use crate::kills::teller::{self as greets, Does, HOME};
use crate::opening::{self, Outside};

#[path = "../cyfrd/host.rs"]
#[expect(dead_code, reason = "each program's tests use a part of it")]
#[expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]
mod host;
#[path = "../../../sanctum/tests/live/teller.rs"]
#[expect(dead_code, reason = "each program's tests use a part of it")]
mod live;

use host::{Host, Says};

/// How long anything here may take that comes by itself.
const SOON: Duration = Duration::from_secs(20);

/// A home's folder, or a folder of what was kept of one, gone with the test.
struct Folder(PathBuf);

impl Folder {
    fn new() -> Self {
        static MADE: AtomicUsize = AtomicUsize::new(0);
        let nth = MADE.fetch_add(1, Ordering::Relaxed);
        let name = format!("cyfrd-rollback-{}-{nth}", std::process::id());
        let folder = std::env::temp_dir().join(name);
        std::fs::DirBuilder::new()
            .mode(0o700)
            .create(&folder)
            .unwrap();
        Self(folder)
    }
}

impl Drop for Folder {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// Every file of a folder but what SQLite shares between connections, as it was
/// at one moment.
type Files = BTreeMap<String, Vec<u8>>;

fn files(folder: &Path) -> Files {
    let files = std::fs::read_dir(folder).unwrap().map(|file| file.unwrap());
    let files = files.filter(|file| file.path().is_file() && file.file_name() != "home.db-shm");
    files
        .map(|file| {
            let name = file.file_name().into_string().unwrap();
            (name, std::fs::read(file.path()).unwrap())
        })
        .collect()
}

/// Who keeps what is known of the home outside its file.
enum Keeps {
    /// A teller that greets, and whoever hosts the home.
    Hosted {
        teller: greets::Teller,
        witness: Host,
        run: Folder,
    },
    /// `cyfr-teller` alone.
    Alone(live::Teller),
}

/// What of it was kept, to be put back.
enum Was {
    Hosted(Vec<prima::teller::Opening>, Option<Mark>),
    Alone(Vec<(String, String)>),
}

impl Keeps {
    fn hosted() -> Self {
        let run = Folder::new();
        Self::Hosted {
            teller: greets::Teller::new(&run.0.join("teller.sock"), Does::Greet),
            witness: Host::new(&run.0.join("witness.sock"), HOME),
            run,
        }
    }

    fn alone() -> Self {
        Self::Alone(live::Teller::start(&[]))
    }

    fn at(&self) -> Outside {
        match self {
            Self::Hosted { run, .. } => Outside {
                teller: run.0.join("teller.sock"),
                witness: Some(run.0.join("witness.sock")),
            },
            Self::Alone(teller) => Outside {
                teller: teller.socket(),
                witness: None,
            },
        }
    }

    /// Has the witness answer nobody, until what it had is put back.
    fn falls_silent(&self) -> Was {
        let had = self.kept();
        match self {
            Self::Hosted { witness, .. } => witness.says(Says::Nothing),
            Self::Alone(teller) => {
                live::docker(&["rm", "--force", &teller.name]);
            }
        }
        had
    }

    /// The teller's folder, and what a witness beside it has.
    fn kept(&self) -> Was {
        match self {
            Self::Hosted {
                teller, witness, ..
            } => Was::Hosted(teller.openings.lock().unwrap().clone(), witness.has()),
            Self::Alone(teller) => {
                let read = |name: &str| {
                    let at = format!("/teller/{name}");
                    let text = live::docker(&["exec", &teller.name, "/usr/bin/cat", &at]);
                    (name.to_owned(), text)
                };
                Was::Alone(["floor", "keyring.json"].map(read).into())
            }
        }
    }

    fn is_hosted(&self) -> bool {
        matches!(self, Self::Hosted { .. })
    }

    /// How far it says that the home has come.
    fn has(&self) -> Option<Mark> {
        match self.kept() {
            Was::Hosted(_, has) => has,
            Was::Alone(files) => {
                let floor: serde_json::Value = serde_json::from_str(&files[0].1).unwrap();
                Some(Mark {
                    generation: serde_json::from_value(floor["generation"].clone()).unwrap(),
                    // Left out where it was told of none.
                    authority_rev: floor["authority_rev"].as_u64().unwrap_or(0),
                })
            }
        }
    }

    /// Puts the teller's folder back as it was, and what a witness beside it
    /// had too where `whole`.
    fn is_put_back(&self, was: &Was, whole: bool) {
        match (self, was) {
            (
                Self::Hosted {
                    teller, witness, ..
                },
                Was::Hosted(openings, has),
            ) => {
                teller.openings.lock().unwrap().clone_from(openings);
                if whole {
                    witness.is_put_back(*has);
                }
                witness.says(Says::Keeps);
            }
            (Self::Alone(teller), Was::Alone(files)) => {
                let _ = Command::new("docker")
                    .args(["rm", "--force", &teller.name])
                    .output();
                let _ = std::fs::remove_file(teller.socket());
                for (name, text) in files {
                    let at = teller.shared.0.join(live::BEGINS).join(name);
                    std::fs::write(&at, text).unwrap();
                    std::fs::set_permissions(&at, PermissionsExt::from_mode(0o644)).unwrap();
                }
                teller.run();
            }
            _ => unreachable!("one was kept of the other"),
        }
    }
}

/// Keeps the fixture's lease while its home opens, serves and closes.
struct Renewal {
    stop: oneshot::Sender<()>,
    task: JoinHandle<LeaseKeeper>,
}

impl Renewal {
    #[expect(
        clippy::disallowed_methods,
        reason = "a test starts work of its own, under no home's scope"
    )]
    fn starts(mut lease: LeaseKeeper) -> Self {
        let (stop, stopped) = oneshot::channel();
        let task = tokio::spawn(async move {
            tokio::select! {
                lost = crate::serve::renews(&mut lease) => panic!("{lost}"),
                _ = stopped => lease,
            }
        });
        Self { stop, task }
    }

    async fn release(self) {
        let _ = self.stop.send(());
        self.task.await.unwrap().release().await.unwrap();
    }
}

/// A home that is open, as whoever is let in finds it.
struct Open {
    home: Home,
    root: Scope,
    lease: Renewal,
}

/// Opens the home in `folder`, or says why it does not.
async fn opens(folder: &Path, at: Outside) -> Result<Open, Stop> {
    let id = prima::HomeId::parse(HOME).unwrap();
    let (opened, lease) = opening::store(id, folder.to_owned(), at.clone(), None).await?;
    let lease = Renewal::starts(lease);
    let mut told = least();
    told["folder"] = folder.to_str().into();
    told["teller"] = at.teller.to_str().into();
    let mut description = described(&told).ok().unwrap();
    let prepared = Prepared::of(&mut description).ok().unwrap();
    let root = Scope::root(Handle::current());
    match opening::home(opened, description, prepared, root.clone()).await {
        Ok(home) => Ok(Open { home, root, lease }),
        Err(stop) => {
            root.close(Instant::now() + SOON).await;
            lease.release().await;
            Err(stop)
        }
    }
}

impl Open {
    fn store(&self) -> &Store {
        self.home.sanctum.store()
    }

    async fn mark(&self) -> Mark {
        self.store().mark().await.unwrap()
    }

    /// Takes `person` out of the home, which waits for no witness.
    async fn takes_out(&self, person: PersonId) -> Mark {
        let before = self.mark().await.authority_rev;
        let began = std::time::Instant::now();
        testing::deny(&self.home.sanctum, person).await;
        assert!(began.elapsed() < Duration::from_secs(2));
        let mark = self.mark().await;
        assert_eq!(mark.authority_rev, before + 1);
        mark
    }

    /// Answers once the witness has all that was taken away.
    async fn is_told(&self) {
        let until = Instant::now() + SOON;
        while self.store().is_behind().await != Ok(false) {
            assert!(Instant::now() < until, "the witness has not all of it");
            sleep(Duration::from_millis(5)).await;
        }
    }

    async fn closes(self) {
        let closed = arca::testkit::closed(self.store());
        self.root.close(Instant::now() + SOON).await;
        self.lease.release().await;
        drop(self.home);
        closed.await;
    }
}

/// Puts `was` in a folder of its own and opens it there. One that is refused is
/// so each time it is asked, and nothing of it is written.
async fn tries(was: &Files, at: Outside) -> Result<(Folder, Open), Stop> {
    let folder = Folder::new();
    for (name, bytes) in was {
        let file = folder.0.join(name);
        std::fs::write(&file, bytes).unwrap();
        std::fs::set_permissions(&file, PermissionsExt::from_mode(0o600)).unwrap();
    }
    match opens(&folder.0, at.clone()).await {
        Ok(open) => Ok((folder, open)),
        Err(stop) => {
            assert!(files(&folder.0) == *was, "it was written: {stop}");
            let again = opens(&folder.0, at).await.map(drop);
            assert_eq!(again, Err(stop.clone()));
            assert!(files(&folder.0) == *was, "it was written: {stop}");
            Err(stop)
        }
    }
}

/// Whether the home in `folder` lets `person` in, as its file has them.
fn lets_in(folder: &Folder, person: PersonId) -> bool {
    let sql = format!("SELECT state FROM sanctum_people WHERE person_id = '{person}'");
    arca::testkit::read_by_hand(&folder.0, &sql)[0][0].1 == "admitted"
}

/// What each file comes to, and what it is found by.
async fn each_row_of_the_table(keeps: Keeps) {
    let hosted = keeps.is_hosted();
    let folder = Folder::new();
    let first = opens(&folder.0, keeps.at()).await.ok().unwrap();
    let sanctum = &first.home.sanctum;
    let mut people = Vec::new();
    for number in 1..=2 {
        people.push(lodger(sanctum, number, false).await.0);
    }
    let [one, other] = people[..] else {
        unreachable!("two are let in");
    };
    let (earlier, earlier_was) = (files(&folder.0), keeps.kept());
    first.closes().await;

    let second = opens(&folder.0, keeps.at()).await.ok().unwrap();
    let before = files(&folder.0);
    // Something is given, and nothing taken away.
    lodger(&second.home.sanctum, 3, false).await;
    let before_was = keeps.kept();
    let told = second.takes_out(one).await;
    second.is_told().await;
    assert_eq!(keeps.has(), Some(told));
    let after = files(&folder.0);
    let after_was = keeps.falls_silent();
    let untold = second.takes_out(other).await;
    let last = files(&folder.0);
    second.closes().await;
    keeps.is_put_back(&after_was, false);
    assert_eq!(keeps.has(), Some(told));

    let refused = |came: Result<(Folder, Open), Stop>, what: &str| match came {
        Err(stop) => {
            assert_eq!(stop.code(), 78, "{what}: {stop}");
            assert!(stop.to_string().contains("put back"), "{what}: {stop}");
        }
        Ok(_) => panic!("{what}: it opens"),
    };
    // What nobody can see opens, and lets in again whoever was taken out.
    let unseen = async |came: Result<(Folder, Open), Stop>, who: PersonId, what: &str| {
        let (folder, open) = came.unwrap_or_else(|why| panic!("{what}: {why}"));
        assert!(lets_in(&folder, who), "{what}");
        open.closes().await;
        // As if it had never been.
        keeps.is_put_back(&after_was, true);
    };

    let what = "the database alone, from before the last opening";
    refused(tries(&earlier, keeps.at()).await, what);
    let what = "the database alone, from the same opening, before what was told";
    refused(tries(&before, keeps.at()).await, what);
    let what = "the database alone, from the same opening, before what was not told";
    unseen(tries(&after, keeps.at()).await, other, what).await;

    let what = "both folders, from before the last opening";
    keeps.is_put_back(&earlier_was, false);
    let came = tries(&earlier, keeps.at()).await;
    if hosted {
        refused(came, what);
    } else {
        unseen(came, one, what).await;
    }
    let what = "both folders, from the same opening, before what was told";
    keeps.is_put_back(&before_was, false);
    let came = tries(&before, keeps.at()).await;
    if hosted {
        refused(came, what);
    } else {
        unseen(came, one, what).await;
    }
    // Of which it is all the same that nobody sees it: nothing was taken away
    // between the two. For one that is hosted it is also everything there is,
    // the witness among it.
    let what = "the database alone, where nothing was taken away since";
    keeps.is_put_back(&before_was, true);
    unseen(tries(&before, keeps.at()).await, one, what).await;

    // The file that was not put back has what nobody was told of. It is told
    // before anybody is let in, and its record is passed without being told
    // again.
    keeps.is_put_back(&after_was, true);
    let (folder, open) = tries(&last, keeps.at()).await.ok().unwrap();
    let mark = Mark {
        generation: untold.generation.next().unwrap(),
        ..untold
    };
    assert_eq!((keeps.has(), open.mark().await), (Some(mark), mark));
    assert!(!lets_in(&folder, one) && !lets_in(&folder, other));
    open.is_told().await;
    if let Keeps::Hosted { witness, .. } = &keeps {
        let told = witness.told();
        let of_it = told.iter().filter(|it| it.generation == mark.generation);
        // The one before was of another file, from before the last was told.
        assert_eq!(of_it.filter(|it| **it == mark).count(), 1, "{told:?}");
    }
    open.closes().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_file_that_was_put_back_is_found_by_whoever_hosts_the_home() {
    each_row_of_the_table(Keeps::hosted()).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_file_that_was_put_back_is_found_by_the_homes_own_teller() {
    each_row_of_the_table(Keeps::alone()).await;
}

/// A home whose witness is gone while it is open goes on taking authority away,
/// says so for as long as it is, and tells of all of it once the witness is
/// there again. A restore that is declared comes past all of that, and is on
/// the witness's disk before the home opens.
async fn goes_on_without_and_after(keeps: Keeps) {
    let folder = Folder::new();
    let open = opens(&folder.0, keeps.at()).await.ok().unwrap();
    let sanctum = open.home.sanctum.clone();
    let [one, other] = [
        lodger(&sanctum, 1, false).await.0,
        lodger(&sanctum, 2, false).await.0,
    ];
    let snapshot = files(&folder.0);
    let mut notices = open.home.notices();
    assert_eq!(*notices.borrow_and_update(), None);

    let had = keeps.falls_silent();
    open.takes_out(one).await;
    let changes = tokio::time::timeout(SOON, notices.changed());
    changes.await.expect("it says so").unwrap();
    let notice = *notices.borrow_and_update();
    assert!(matches!(notice, Some(Notice::Unwitnessed { .. })));
    // It goes on, and is not at rest: something is owed.
    let last = open.takes_out(other).await;
    assert!(!open.home.rests().await);

    keeps.is_put_back(&had, true);
    open.is_told().await;
    assert_eq!(keeps.has(), Some(last));
    let changes = tokio::time::timeout(SOON, notices.changed());
    changes.await.expect("it is over").unwrap();
    assert_eq!(*notices.borrow_and_update(), None);
    drop(sanctum);
    open.closes().await;

    let home = prima::HomeId::parse(HOME).unwrap();
    let restored = Folder::new();
    for (name, bytes) in &snapshot {
        let file = restored.0.join(name);
        std::fs::write(&file, bytes).unwrap();
        std::fs::set_permissions(&file, PermissionsExt::from_mode(0o600)).unwrap();
    }
    Store::declare_restore(&restored.0, home, opening::DOMAINS).unwrap();
    let open = opens(&restored.0, keeps.at()).await.ok().unwrap();
    let mark = open.mark().await;
    assert_eq!(mark.generation, last.generation.next().unwrap());
    assert_eq!(mark.authority_rev, last.authority_rev + 1);
    assert_eq!(keeps.has(), Some(mark));
    open.closes().await;
    let stop = tries(&snapshot, keeps.at()).await.map(drop).unwrap_err();
    assert_eq!(stop.code(), 78, "{stop}");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_hosted_home_goes_on_without_its_witness_and_comes_past_it_by_a_restore() {
    goes_on_without_and_after(Keeps::hosted()).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_home_of_its_own_goes_on_without_its_teller_and_comes_past_it_by_a_restore() {
    goes_on_without_and_after(Keeps::alone()).await;
}
