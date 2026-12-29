// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A program that waited while its virtual machine may have slept. It is gone on
//! with where its Locus says that the machine went on from where it was, and by
//! nobody's word else: then it is begun anew, and what was there is told nothing.

use std::time::Duration;

use opus::testkit::locus::backends::Operation;
use opus::testkit::programs::brain::FakeBrain;
use opus::{Brain, BrainPosted};
use prima::locus::attested::{Incarnation, Vm};

use super::brain::{COMMAND, going_on, hears, saying, starting, thinker};
use super::*;

const CHANGED: &str = "It could not be shown to have stayed as it was while it waited.";

/// The disk `n`, at so many checkpoints, and whether the last is of the machine
/// that runs.
fn vm(n: u8, checkpoint: u64, resumed: bool) -> Vm {
    let disk = Incarnation::read(&format!("{n:032x}")).unwrap();
    Vm {
        disk,
        checkpoint,
        resumed,
    }
}

impl Home {
    /// One whose person's programs run in the machine `vm`.
    async fn in_a_machine(vm: Vm) -> (Self, FakeBrain) {
        let home = Self::open().await;
        home.is_in(Some(vm));
        let brain = FakeBrain::plays(&home.backends, COMMAND);
        home.creates(&thinker()).await.unwrap();
        (home, brain)
    }

    fn is_in(&self, vm: Option<Vm>) {
        self.backends.has_vm(&self.athanor().to_string(), vm);
    }

    /// The turn `n` has the brain do its work, and leaves it to rest.
    async fn does_a_turn(&self, n: u8) {
        let start = if n == 1 {
            starting()
        } else {
            going_on("session-1", &[])
        };
        let mut brain = self.thinks(&self.turn(n, 1), start).await.unwrap();
        works(&mut brain, n).await;
        assert_eq!(brain.rest().await, None);
    }
}

async fn works(brain: &mut Brain, n: u8) {
    let posted = brain.post(saying(&format!("p{n}"), "Hello.")).await;
    assert_eq!(posted, Ok(BrainPosted::Taken));
    assert_eq!(hears(brain).await, "said Hello.");
    hears(brain).await;
}

/// However often it slept meanwhile, and whether it did, the same process goes on
/// and is asked for once before each time it is given work again.
#[tokio::test]
async fn a_brain_goes_on_with_the_machine_it_was_in() {
    let (home, brain) = Home::in_a_machine(vm(1, 0, false)).await;
    home.does_a_turn(1).await;
    let process = home.backends.running().remove(0).0;
    for (n, is) in [
        (2, vm(1, 0, false)),
        (3, vm(1, 1, true)),
        (4, vm(1, 1, true)),
        // It was to be put to sleep twice, and the first came to nothing.
        (5, vm(1, 3, true)),
    ] {
        home.is_in(Some(is));
        home.does_a_turn(n).await;
        assert_eq!(home.backends.found_again(), usize::from(n - 1), "{n}");
    }
    assert_eq!(home.backends.running().remove(0).0, process);
    assert_eq!(brain.heard("start").len(), 1);
}

/// One that runs in no machine never slept, and is asked for by nobody.
#[tokio::test]
async fn a_brain_in_no_machine_is_not_looked_for() {
    let (home, brain) = Home::in_a_machine(vm(1, 0, false)).await;
    home.is_in(None);
    home.does_a_turn(1).await;
    home.does_a_turn(2).await;
    assert_eq!(home.backends.found_again(), 0);
    assert_eq!(brain.heard("start").len(), 1);
}

/// Each way it may not be the machine it was: the session is over, nothing is said
/// to what is there, and the turn goes on with one that begins now.
#[tokio::test]
async fn a_brain_whose_machine_is_another_is_begun_anew() {
    type Change = fn(&Home);
    let ways: [(&str, Change); 7] = [
        ("another disk", |home| home.is_in(Some(vm(2, 2, true)))),
        ("another disk at the first", |home| {
            home.is_in(Some(vm(2, 1, true)));
        }),
        ("it went back", |home| home.is_in(Some(vm(1, 0, false)))),
        ("it slept, and another booted", |home| {
            home.is_in(Some(vm(1, 2, false)));
        }),
        ("another booted", |home| home.is_in(Some(vm(1, 1, false)))),
        ("nothing is said of it", |home| home.is_in(None)),
        ("somebody else says so", |home| {
            home.is_in(Some(vm(1, 2, true)));
            home.backends.is_forged();
        }),
    ];
    for (why, change) in ways {
        let (home, brain) = Home::in_a_machine(vm(1, 1, true)).await;
        home.does_a_turn(1).await;
        let process = home.backends.running().remove(0).0;
        let told = home.backends.told(&process);
        change(&home);
        if why == "somebody else says so" {
            // Nor does anything begin by that word.
            let turn = home.turn(2, 1);
            let refused = home.thinks(&turn, going_on("session-1", &[])).await;
            assert_eq!(refused.err().unwrap().reason.as_str(), "session_ended");
        } else {
            home.does_a_turn(2).await;
            assert_eq!(brain.heard("start").len(), 2, "{why}");
        }
        assert_eq!(home.backends.told(&process), told, "{why}");
        let listed = home.lists().await.remove(0);
        let ended = listed["ended"].as_array().unwrap().iter();
        let reasons: Vec<_> = ended.map(|it| it["reason"].as_str().unwrap()).collect();
        assert!(reasons.contains(&CHANGED), "{why}: {reasons:?}");
        // It is no fault of the program's, which may begin again at once.
        assert_eq!(listed["faults"], Value::Null, "{why}");
    }
}

/// What one session heard of the disk holds for every other of its person: a
/// machine that says less than any of them heard is an earlier one.
#[tokio::test]
async fn no_session_goes_back_behind_what_another_heard() {
    let (home, brain) = Home::in_a_machine(vm(1, 1, true)).await;
    home.backends.plays("the-shell", || echoes);
    home.creates(&shell()).await.unwrap();
    home.does_a_turn(1).await;
    // The terminal begins with what is there by then.
    home.is_in(Some(vm(1, 5, true)));
    home.opens("shell").await.unwrap();
    // To the brain alone this would be a later one.
    home.is_in(Some(vm(1, 3, true)));
    home.does_a_turn(2).await;
    assert_eq!(brain.heard("start").len(), 2);
}

/// While nobody can say, nothing is given to a terminal whose service was out of
/// sight, and it is not over. Then it is what it is said to be.
#[tokio::test(start_paused = true)]
async fn a_terminal_out_of_sight_is_found_again_before_it_is_typed_at() {
    for (is, goes_on) in [(vm(1, 2, true), true), (vm(1, 2, false), false)] {
        let home = Home::open().await;
        home.is_in(Some(vm(1, 1, true)));
        home.backends.plays("the-shell", || echoes);
        home.creates(&shell()).await.unwrap();
        let session = home.opens("shell").await.unwrap();
        let process = home.backends.running().remove(0).0;
        let _speaks = home.speaks();
        // Its lease is asked for and not heard of, and it is another by then.
        home.backends.loses(Operation::Renew);
        home.backends.loses(Operation::Status);
        home.backends.loses(Operation::Open);
        tokio::time::sleep(Duration::from_secs(6)).await;
        home.is_in(Some(is));
        let no = home.types("shell", session, "typed").await.unwrap_err();
        assert_eq!(refused(&no), (Class::Unavailable, "programs_unavailable"));
        assert_eq!(home.stands().await.0, "open");
        assert!(home.backends.told(&process).is_empty());
        let typed = home.types("shell", session, "typed").await;
        assert_eq!(typed.is_ok(), goes_on);
        assert_eq!(home.backends.told(&process).is_empty(), !goes_on);
        let stands = home.stands().await;
        let ended = ("ended".to_owned(), Some(CHANGED.to_owned()));
        assert_eq!(stands == ended, !goes_on, "{stands:?}");
    }
}

/// As soon as the service is heard again it is asked what the machine is, whether
/// or not anybody uses what runs there.
#[tokio::test(start_paused = true)]
async fn a_machine_that_was_changed_out_of_sight_ends_its_sessions_as_it_is_seen() {
    for (is, goes_on) in [(vm(1, 1, true), true), (vm(2, 0, false), false)] {
        let home = Home::open().await;
        home.is_in(Some(vm(1, 1, true)));
        home.backends.plays("the-shell", || echoes);
        home.creates(&shell()).await.unwrap();
        home.opens("shell").await.unwrap();
        let _speaks = home.speaks();
        home.backends.loses(Operation::Renew);
        tokio::time::sleep(Duration::from_secs(2)).await;
        home.is_in(Some(is));
        tokio::time::sleep(Duration::from_secs(20)).await;
        let state = home.stands().await.0;
        assert_eq!(state == "open", goes_on, "{state}");
        assert_eq!(home.backends.found_again(), 0, "nobody used it");
    }
}
