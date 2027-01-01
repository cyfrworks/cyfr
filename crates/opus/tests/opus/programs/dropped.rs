// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whoever asks for a session may stop at any moment: a turn that is stopped
//! lets go of what it waits for wherever that is. Nothing of it is left open,
//! nothing counts against what its person may have open, and nothing runs.

use std::pin::pin;
use std::time::Duration;

use arca::Lane;
use opus::testkit::programs::brain::FakeBrain;
use opus::{BrainStart, PROGRAMS_CHANGED};

use super::brain::{going_on, hears, saying, starting, thinker, thread};
use super::*;
use crate::support::stops;

/// What `work` comes to where `meanwhile` is done once it has waited so many
/// times, and whether it was done before.
pub(super) async fn held<T>(
    work: impl Future<Output = T>,
    waits: usize,
    meanwhile: impl Future<Output = ()>,
) -> (T, bool) {
    let mut work = pin!(work);
    match stops(&mut work, waits).await {
        Some(done) => (done, true),
        None => {
            meanwhile.await;
            (work.await, false)
        }
    }
}

impl Home {
    async fn sessions_open(&self) -> usize {
        let listed = self.lists().await;
        let open = listed.iter().map(|it| it["sessions"].as_array().unwrap());
        open.map(Vec::len).sum()
    }

    /// Waits until as many sessions are open as are said, and as many
    /// processes run. Whatever was handed to the writer is done by then.
    async fn comes_to(&self, open: usize) {
        let store = self.sanctum.store();
        let mut changed = store.signal(PROGRAMS_CHANGED);
        store
            .write(Lane::Normal, |_| Ok::<_, Refusal>(()))
            .await
            .unwrap();
        let settles = async {
            while self.sessions_open().await != open {
                changed.changed().await.unwrap();
            }
            self.backends.until_running(open).await;
        };
        let soon = tokio::time::timeout(Duration::from_secs(5), settles).await;
        let left = self.lists().await;
        soon.unwrap_or_else(|_| panic!("it is left with {left:?}"));
    }

    /// One with a program of each way.
    async fn with_each() -> Self {
        let home = Self::open().await;
        home.backends.plays("the-shell", || echoes);
        FakeBrain::plays(&home.backends, brain::COMMAND);
        for program in [shell(), thinker(), server::server()] {
            home.creates(&program).await.unwrap();
        }
        home
    }
}

#[tokio::test]
async fn a_terminal_nobody_waits_for_is_not_open() {
    let home = Home::with_each().await;
    let _speaks = home.speaks();
    let mut waits = 0;
    let session = loop {
        if let Some(opened) = stops(home.opens("shell"), waits).await {
            break opened.unwrap();
        }
        home.comes_to(0).await;
        waits += 1;
    };
    assert!(waits >= 4, "{waits}");
    home.comes_to(1).await;
    home.types("shell", session, "ls").await.unwrap();
}

#[tokio::test]
async fn a_brain_a_stopped_turn_asked_for_is_not_open() {
    let home = Home::with_each().await;
    let _speaks = home.speaks();
    let turn = home.turn(1, 1);
    let mut waits = 0;
    let mut brain = loop {
        if let Some(begun) = stops(home.thinks(&turn, starting()), waits).await {
            break begun.unwrap();
        }
        home.comes_to(0).await;
        waits += 1;
    };
    assert!(waits >= 8, "{waits}");
    // The same of one that rests, as the next turn goes on with it.
    let next = home.turn(2, 1);
    for waits in 0.. {
        brain.post(saying("p", "Hi.")).await.unwrap();
        hears(&mut brain).await;
        hears(&mut brain).await;
        assert_eq!(brain.rest().await, None);
        let goes_on = home.thinks(&next, going_on("session-1", &[]));
        if let Some(gone_on) = stops(goes_on, waits).await {
            drop(gone_on.unwrap());
            break;
        }
        // One that is let go of before it is anybody's goes on resting.
        let is_resting = async {
            home.sanctum
                .store()
                .write(Lane::Normal, |_| Ok::<_, Refusal>(()))
                .await
                .unwrap();
            home.sessions_open().await
        };
        assert!(is_resting.await <= 1);
        brain = home
            .thinks(&next, going_on("session-1", &[]))
            .await
            .unwrap();
        home.comes_to(1).await;
    }
    home.comes_to(0).await;
}

/// Nobody has written down yet that they were let go of, and the next opens
/// all the same.
#[tokio::test]
async fn what_was_let_go_of_counts_for_nothing() {
    const MOST: u8 = 16;
    let home = Home::with_each().await;
    let thinks = async |n| {
        let start = BrainStart {
            thread: thread(n),
            ..starting()
        };
        home.thinks(&home.turn(n, 1), start).await.unwrap()
    };
    let mut open = Vec::new();
    for n in 1..=MOST {
        open.push(thinks(n).await);
    }
    drop(open);
    assert_eq!(home.sessions_open().await, usize::from(MOST));
    let _next = thinks(MOST + 1).await;
    assert_eq!(home.sessions_open().await, 1, "the others are over");
}

#[tokio::test]
async fn what_a_program_is_asked_once_ends_with_whoever_asks() {
    let home = Home::with_each().await;
    let _speaks = home.speaks();
    let by = home.asking().await;
    let programs = home.opus.programs();
    let mut waits = 0;
    while stops(programs.models(&by, "thinker"), waits)
        .await
        .is_none()
    {
        home.comes_to(0).await;
        waits += 1;
    }
    assert!(waits >= 8, "{waits}");
    home.comes_to(0).await;
}

/// A start that whoever asked for it left holds up no other program of the
/// home: each opens as it would with none.
#[tokio::test]
async fn a_server_of_tools_nobody_waits_for_holds_up_no_other_program() {
    let told = server::Told::default();
    let home = Home::with_each().await;
    told.plays(&home);
    let _speaks = home.speaks();
    home.connects().await.unwrap();
    home.uses(json!({})).await.unwrap();
    let soon = Duration::from_secs(5);
    for waits in 0.. {
        // The home has to greet the service anew, whoever comes first.
        home.backends.starts_again();
        let used = stops(home.uses(json!({ "a": waits })), waits);
        let used = tokio::time::timeout(soon, used).await;
        let is_done = used.expect("it goes on as far as it came").is_some();
        let others = async {
            let terminal = home.opens("shell").await.unwrap();
            let brain = home.thinks(&home.turn(1, 1), starting()).await.unwrap();
            home.closes("shell", terminal).await.unwrap();
            drop(brain);
        };
        let opened = tokio::time::timeout(soon, others).await;
        assert!(
            opened.is_ok(),
            "they wait for what was let go of at {waits}"
        );
        if is_done {
            break;
        }
    }
}

/// The one process of a server of tools is everybody's: whoever comes next
/// goes on with it wherever another stopped waiting.
#[tokio::test]
async fn a_server_of_tools_is_started_once_whoever_stops_waiting() {
    let told = server::Told::default();
    let home = Home::with_each().await;
    told.plays(&home);
    let _speaks = home.speaks();
    home.connects().await.unwrap();
    home.uses(json!({})).await.unwrap();
    for waits in 0.. {
        // Another start of the service has no process of it.
        home.backends.starts_again();
        let is_done = stops(home.uses(json!({ "a": waits })), waits)
            .await
            .is_some();
        let said = home.uses(json!({ "b": waits })).await.unwrap();
        assert_eq!(said, json!([{ "b": waits }]));
        home.comes_to(1).await;
        if is_done {
            break;
        }
    }
}

/// An end that could not be written down is tried again after a pause, and not as
/// fast as that fails: a home that can write nothing is not kept at work by it. What
/// ends meanwhile has it tried again too.
#[tokio::test]
async fn an_end_that_could_not_be_written_down_is_tried_again_after_a_while() {
    let (home, _) = Home::with_brain().await;
    let _speaks = home.speaks();
    let brain = home.thinks(&home.turn(1, 1), starting()).await.unwrap();
    home.comes_to(1).await;
    // What goes on is read first, and then the end is written.
    let store = home.sanctum.store();
    arca::testkit::runs_over(store, 1);
    drop(brain);
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert!(!arca::testkit::none_ran_over(store), "it was tried");
    assert_eq!(home.sessions_open().await, 1, "it was tried again at once");
    let terminal = home.opens("thinker").await.unwrap();
    home.closes("thinker", terminal).await.unwrap();
    home.comes_to(0).await;
}
