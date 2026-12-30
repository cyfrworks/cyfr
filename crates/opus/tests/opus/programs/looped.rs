// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A program that ends by its own fault each time it is started: it is held
//! back for longer each time, whichever version of it runs, until its person
//! changes it or it runs well again.

use opus::testkit::programs::brain::FakeBrain;

use super::brain::{starting, thinker};
use super::server::{Told, server};
use super::*;
use crate::support::Folder;

const SECOND: u64 = 1_000;
const MINUTE: u64 = 60 * SECOND;

fn dies() -> Value {
    json!({ "do": "die" })
}

fn starts(told: &Told) -> usize {
    let methods = told.methods();
    methods.iter().filter(|it| *it == "initialize").count()
}

impl Home {
    /// How long the next start of its server of tools waits, as whoever uses
    /// it is told.
    async fn waits(&self) -> String {
        let no = self.uses(json!({})).await.unwrap_err();
        assert_eq!(refused(&no), (Class::Unavailable, "program_held_back"));
        let sentence = no.refusal().message.to_string();
        let (_, wait) = sentence.split_once("started again in ").expect(&sentence);
        wait.split_once('.').unwrap().0.to_owned()
    }
}

/// The first end is no loop, and the next start is at once. After that each
/// waits longer, up to a bound, and a call in between is told for how long.
#[tokio::test]
async fn a_program_that_ends_badly_each_time_waits_longer_before_each_start() {
    let (home, told) = Home::with_server().await;
    let _speaks = home.speaks();
    home.uses(dies()).await.unwrap_err();
    home.uses(dies()).await.unwrap_err();
    assert_eq!(starts(&told), 2);
    for (wait, says) in [
        (2 * SECOND, "2 seconds"),
        (10 * SECOND, "10 seconds"),
        (MINUTE, "1 minute"),
        (5 * MINUTE, "5 minutes"),
        (15 * MINUTE, "15 minutes"),
        (15 * MINUTE, "15 minutes"),
    ] {
        let before = starts(&told);
        assert_eq!(home.waits().await, says);
        home.clock.advance_ms(wait - 1);
        assert_eq!(home.waits().await, "1 second");
        assert_eq!(starts(&told), before, "nothing was started meanwhile");
        // Its person looks after it at its terminal meanwhile.
        let repairs = home.opens("tools").await.unwrap();
        home.closes("tools", repairs).await.unwrap();
        home.clock.advance_ms(1);
        let no = home.uses(dies()).await.unwrap_err();
        assert_eq!(no.class(), Class::Uncertain, "it was started, and used");
        assert_eq!(starts(&told), before + 1);
    }
}

/// What a program did in a folder that was emptied is held against it no more.
#[tokio::test]
async fn a_program_whose_folder_was_emptied_is_held_back_no_more() {
    let (home, _told) = Home::with_server().await;
    let _speaks = home.speaks();
    let mut keeps = server();
    keeps["program"] = "keeps".into();
    keeps["folder"] = json!({ "kept": { "megabytes": 16 } });
    home.creates(&keeps).await.unwrap();
    home.moves("mine", "keeps").await;
    for _ in 0..2 {
        home.uses(dies()).await.unwrap_err();
    }
    assert_eq!(home.waits().await, "2 seconds");
    let folder = home.keeps("keeps").await.unwrap()["folder"]["folder"].take();
    home.empties("keeps", folder.as_str().unwrap())
        .await
        .unwrap();
    home.uses(json!({})).await.unwrap();
}

/// A program that stops by itself once it is done is started for each use.
/// One that stops as well as it may and has not answered did not do what it
/// was asked.
#[tokio::test]
async fn a_program_that_ends_well_while_nobody_asks_it_anything_is_held_back_by_nothing() {
    let (home, told) = Home::with_server().await;
    let _speaks = home.speaks();
    for nth in 1..=12 {
        let args = json!({ "do": "leave", "nth": nth });
        assert_eq!(home.uses(args.clone()).await.unwrap(), json!([args]));
        assert_eq!(starts(&told), nth);
    }
    assert_eq!(
        home.stands().await,
        ("ended".into(), Some("It ended.".into()))
    );
    for _ in 0..2 {
        let no = home.uses(json!({ "do": "stop" })).await.unwrap_err();
        assert_eq!(no.class(), Class::Uncertain);
    }
    assert_eq!(home.waits().await, "2 seconds");
}

/// The clock is set back by a day: a program that waited for a moment waits
/// for no day, and is held back again where it still fails.
#[tokio::test]
async fn a_clock_that_was_set_back_holds_no_program_back() {
    let (home, _told) = Home::with_server().await;
    let _speaks = home.speaks();
    for _ in 0..2 {
        home.uses(dies()).await.unwrap_err();
    }
    assert_eq!(home.waits().await, "2 seconds");
    home.clock.set_back_ms(24 * 60 * MINUTE);
    let no = home.uses(dies()).await.unwrap_err();
    assert_eq!(no.class(), Class::Uncertain, "it was started, and used");
    assert_eq!(home.waits().await, "10 seconds");
}

/// Another start of the service holds nothing against it, and the home does.
#[tokio::test]
async fn a_program_is_held_back_over_a_restart_of_the_service_and_of_the_home() {
    let folder = Folder::new();
    let backends = FakeBackends::serve().await;
    let at = backends.address();
    let home = Home::within(&folder, backends, at).await;
    let told = Told::default();
    told.plays(&home);
    home.signs_for(&server::server(), false).await;
    home.connects().await.unwrap();
    for _ in 0..2 {
        home.uses(dies()).await.unwrap_err();
    }
    assert_eq!(home.waits().await, "2 seconds");
    home.backends.starts_again();
    assert_eq!(home.waits().await, "2 seconds");
    let backends = home.gives_up().await;
    let at = backends.address();
    let home = Home::within(&folder, backends, at).await;
    home.opus.settle().await.unwrap();
    assert_eq!(home.waits().await, "2 seconds");
    home.clock.advance_ms(2 * SECOND);
    home.uses(json!({})).await.unwrap();
    home.gives_up().await;
}

/// A change of it is another try, and so is one that ran well for a while.
#[tokio::test]
async fn a_program_is_held_back_no_more_once_it_is_changed_or_ran_well() {
    let (home, told) = Home::with_server().await;
    let _speaks = home.speaks();
    for _ in 0..2 {
        home.uses(dies()).await.unwrap_err();
    }
    assert_eq!(home.waits().await, "2 seconds");
    let mut changed = server::server();
    changed.as_object_mut().unwrap().remove("way");
    changed["seen"] = 1.into();
    changed["hosts"] = json!(["api.example.com"]);
    home.update(raw(&changed)).await.unwrap();
    for _ in 0..2 {
        home.uses(dies()).await.unwrap_err();
    }
    assert_eq!(home.waits().await, "2 seconds");
    home.clock.advance_ms(2 * SECOND);
    home.uses(json!({})).await.unwrap();
    // It goes on for a while, and what it ends by then is the first again.
    home.clock.advance_ms(5 * MINUTE);
    home.uses(dies()).await.unwrap_err();
    let before = starts(&told);
    home.uses(json!({})).await.unwrap();
    assert_eq!(starts(&told), before + 1);
}

/// Whatever ended all of a program's brains at once ended it once, whether
/// they end in one moment or not and wherever the clock was set meanwhile.
/// Each start after that is another try.
#[tokio::test]
async fn brains_that_end_together_are_one_fault() {
    let clocks: [fn(&Clock); 3] = [
        |clock| clock.advance_ms(SECOND),
        |_| (),
        |clock| clock.set_back_ms(SECOND),
    ];
    for (which, sets) in clocks.into_iter().enumerate() {
        let home = Home::open().await;
        let _speaks = home.speaks();
        FakeBrain::scripted(&home.backends, brain::COMMAND, |told| {
            (told["t"] == "post").then(|| vec![json!({ "t": "ending", "why": "unreadable" })])
        });
        home.creates(&thinker()).await.unwrap();
        let begins = async |nth: u8| {
            let start = opus::BrainStart {
                thread: brain::thread(nth),
                ..starting()
            };
            home.thinks(&home.turn(nth, 1), start).await
        };
        let fails = async |brain: &mut opus::Brain| {
            drop(brain.post(brain::saying("p", "Hi.")).await);
            brain::over(brain).await;
        };
        let mut brains = Vec::new();
        for nth in 1..=6 {
            brains.push(begins(nth).await.unwrap());
        }
        sets(&home.clock);
        for brain in &mut brains {
            fails(brain).await;
        }
        // The first alone keeps nobody waiting.
        let next = begins(7).await;
        let mut next = next.unwrap_or_else(|why| panic!("clock {which}: {why}"));
        fails(&mut next).await;
        let no = begins(8).await.unwrap_err();
        assert_eq!(no.reason.as_str(), "program_held_back", "clock {which}");
        assert!(no.message.contains("in 2 seconds"), "clock {which}: {no}");
    }
}

/// The same of a brain that ends as it starts. What its person ends is no
/// fault of the program's.
#[tokio::test]
async fn a_brain_that_ends_as_it_starts_is_held_back() {
    let home = Home::open().await;
    let _speaks = home.speaks();
    let ends = Arc::new(Mutex::new(false));
    let is_ending = ends.clone();
    let program = FakeBrain::scripted(&home.backends, brain::COMMAND, move |told| {
        let ends = told["t"] == "start" && *is_ending.lock().unwrap();
        ends.then(|| vec![json!({ "t": "ending", "why": "ended" })])
    });
    home.creates(&thinker()).await.unwrap();
    let turn = home.turn(1, 1);
    for _ in 0..4 {
        home.thinks(&turn, starting()).await.unwrap().end().await;
    }
    *ends.lock().unwrap() = true;
    for _ in 0..2 {
        let no = home.thinks(&turn, starting()).await.unwrap_err();
        assert_eq!(no.reason.as_str(), "session_ended");
    }
    let no = home.thinks(&turn, starting()).await.unwrap_err();
    assert_eq!(no.reason.as_str(), "program_held_back");
    assert_eq!(program.heard("start").len(), 6);
    // Its own updater is a way to repair it.
    let by = home.asking().await;
    assert!(
        home.opus
            .programs()
            .updates(&by, "thinker", 1)
            .await
            .is_ok()
    );
    *ends.lock().unwrap() = false;
    assert!(home.thinks(&turn, starting()).await.is_ok());
}
