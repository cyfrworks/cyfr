// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a session of a program comes to when the home's process ends at any
//! of its writes, while the service that runs its programs goes on: as it is
//! opened, typed at and closed, and as its program is removed.
//!
//! The home is opened again after it. The session is over by then and said
//! to be once, nothing of it runs and nothing is typed twice, and whatever
//! its program kept is there for as long as the program is.

use std::cell::Cell;
use std::path::Path;
use std::sync::Mutex;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

use arca::testkit::{Point, read_by_hand};

use super::*;
use crate::ending::{Case, Folder, ended_at, ends_there, runtime, said, says, started_for};

/// The process, by its name among the tests.
const OPENS: &str = "programs::crash::the_process_that_opens_a_program";
/// The key the terminal is opened under, by the process and by whoever asks
/// again.
const KEY: &str = "once";
/// How many processes are ended at once: each has a service beside it.
const AT_ONCE: usize = 6;

/// A home whose person has a program that keeps a folder.
async fn made(folder: &Path) {
    let backends = FakeBackends::serve().await;
    let at = backends.endpoint();
    let home = Home::within(folder, backends, at).await;
    home.signs_for(&shell(), false).await;
    home.gives_up().await;
}

/// The other process. It says how far it came as soon as it is so.
#[tokio::test]
async fn the_process_that_opens_a_program() {
    let Some(folder) = started_for() else {
        return;
    };
    let beside = FakeBackends::serve().await;
    let at = BackendsEndpoint {
        url: said(&folder),
        ..beside.endpoint()
    };
    says(&folder, "");
    let home = Home::within(&folder, beside, at).await;
    let _speaks = home.speaks();
    ends_there();
    let session = home.acts(keyed(KEY, &opening("shell"))).await.unwrap();
    let session = session["opened"]["session"].as_str().unwrap();
    let session = RunId::parse(session).unwrap();
    says(&folder, "opened");
    home.types("shell", session, "typed").await.unwrap();
    says(&folder, "typed");
    home.closes("shell", session).await.unwrap();
    says(&folder, "closed");
    home.deletes("shell").await.unwrap();
    says(&folder, "deleted");
}

/// How far it had come, as the rows of its home say.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Came {
    /// Nobody opened it.
    Nowhere,
    /// It was written down, and may have been asked for.
    Opening,
    /// The service said that it runs.
    Open,
    Closed,
    Deleted,
}

fn came_to(folder: &Path) -> Came {
    if read_by_hand(folder, "SELECT 1 FROM opus_programs").is_empty() {
        return Came::Deleted;
    }
    let sessions = read_by_hand(folder, "SELECT state FROM opus_sessions");
    match sessions.first().map(|row| &*row[0].1) {
        None => Came::Nowhere,
        Some("opening") => Came::Opening,
        Some("open") => Came::Open,
        Some(_) => Came::Closed,
    }
}

/// Goes on with the home as the process left it, on the service that went on
/// meanwhile. `waits` is what it waits for, for whoever reads that it never
/// came.
async fn goes_on(folder: &Path, backends: FakeBackends, how: &str, waits: &Cell<&str>) -> Came {
    let (told, came) = (said(folder), came_to(folder));
    let typed = |home: &Home| {
        let running = home.backends.running().into_iter();
        let told = running.flat_map(|(id, _)| home.backends.told(&id));
        told.filter(|it| it == b"typed").count()
    };
    let at = backends.endpoint();
    let home = Home::within(folder, backends, at).await;
    assert!(typed(&home) <= 1, "{how}: it was typed once");
    home.opus.settle().await.unwrap();
    let _speaks = home.speaks();
    waits.set("the service to end what ran");
    home.backends.until_running(0).await;
    if came == Came::Deleted {
        assert!(home.lists().await.is_empty(), "{how}");
        waits.set("the folder to be removed");
        home.until_folders(&[]).await;
    } else {
        assert_ne!(told, "deleted", "{how}");
        if came > Came::Nowhere {
            assert_eq!(home.stands().await.0, "ended", "{how}");
        }
        // Asked for again under its key it is the one there was, or one that
        // is opened now, or nobody can say what came of it.
        waits.set("the program to be opened again");
        let again = home.acts(keyed(KEY, &opening("shell"))).await;
        match again {
            Ok(_) => {}
            Err(why) => {
                assert_eq!((why.class(), &*told), (Class::Uncertain, ""), "{how}");
            }
        }
        let opens = home.opens("shell").await;
        assert!(opens.is_ok(), "{how}: {opens:?}");
        let folder = home.backends.running().pop().unwrap().1.process.home_id;
        waits.set("its folder alone to be kept");
        home.until_folders(&[&folder.unwrap()]).await;
    }
    waits.set("the home to be let go");
    home.gives_up().await;
    // Each end is owed once to whoever waits for it.
    let ends = "SELECT source_id FROM outbox WHERE kind = 'opus.session.ended'";
    let mut ends: Vec<_> = read_by_hand(folder, ends)
        .into_iter()
        .map(|row| row[0].1.clone())
        .collect();
    let all = ends.len();
    ends.sort();
    ends.dedup();
    assert_eq!(ends.len(), all, "{how}");
    assert_eq!(all, usize::from(came > Came::Nowhere), "{how}: {came:?}");
    came
}

#[test]
fn a_session_is_over_and_nothing_runs_from_wherever_the_home_ended() {
    let home = Case(Folder::new());
    runtime().block_on(made(&home.0));
    let came = Mutex::new(Vec::new());
    let next = AtomicUsize::new(0);
    std::thread::scope(|scope| {
        for _ in 0..AT_ONCE {
            scope.spawn(|| {
                // The service answers while this waits for the process.
                let runtime = tokio::runtime::Builder::new_multi_thread()
                    .worker_threads(1)
                    .enable_all()
                    .build()
                    .unwrap();
                while let Some(point) = Point::ALL.get(next.fetch_add(1, Ordering::Relaxed)) {
                    for passes in 0.. {
                        let backends = runtime.block_on(FakeBackends::serve());
                        backends.plays("the-shell", || echoes);
                        let at = backends.endpoint().url;
                        let (case, ended) = ended_at(&home.0, OPENS, &at, (*point, passes));
                        let killed = !ended.success();
                        let how = format!("after {point:?}, past {passes}");
                        let waits = Cell::new("the home to open");
                        let how_far = runtime.block_on(async {
                            let gone_on = goes_on(&case.0, backends, &how, &waits);
                            tokio::time::timeout(Duration::from_secs(20), gone_on).await
                        });
                        let how_far = how_far
                            .unwrap_or_else(|_| panic!("{how}: it waits for {}", waits.get()));
                        came.lock().unwrap().push((how_far, *point));
                        if !killed {
                            assert_eq!(how_far, Came::Deleted, "{how}");
                            break;
                        }
                    }
                }
            });
        }
    });
    let came = came.into_inner().unwrap();
    for at in [
        Came::Nowhere,
        Came::Opening,
        Came::Open,
        Came::Closed,
        Came::Deleted,
    ] {
        let at = (at, Point::Write);
        assert!(came.contains(&at), "{at:?} is not among {came:?}");
    }
}
