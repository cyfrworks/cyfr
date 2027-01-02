// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person does in a home whose transactions have the time they have
//! where it is served, and not as long as they take: a statement that still
//! runs after a quarter of a second is stopped, and none is written that is
//! not at its end by two. Every other test of Aqua has a home that lets them.

use opus::testkit::Scripted;
use sanctum::testing::person;
use serde_json::{Value, json};

use aqua::ops::MessageSendAnswer;

use super::assistant::{attached, piece};
use super::turns::{Home, ended, home, lines, me, says};

/// As many messages of a thread as a turn is told at most.
const TOLD: usize = 40;

/// A home whose transactions have the time they have where it is served.
fn served(script: Scripted) -> Home {
    let home = home(script);
    arca::testkit::keeps_time(home.sanctum.store());
    home
}

/// `me` says `said` under `key`. Where the Gate had no time to decide, which
/// a machine that is busy enough has it be, they ask again as a person would.
async fn sends(home: &Home, key: &str, said: &Value) -> MessageSendAnswer {
    loop {
        match home.send(&person(me()), key, said.clone()).await {
            Ok(sent) => return sent,
            Err(why) => assert!(why.says_nothing(), "{why:?}"),
        }
    }
}

/// The first thing that is said in a home is said there for the first time,
/// which takes it longer than ever after: on a slow machine longer than the
/// quarter second, and the store writes what came to its end late. It is
/// said and answered, with what it attaches.
#[tokio::test]
async fn the_first_message_of_a_home_is_said_and_answered_in_the_time_it_has() {
    let home = served(Scripted::default().then(ended(&says("Hello."))));
    let (bytes, file) = attached("cat.png", 900);
    let said = json!({ "body": "See this", "attachments": [file] });
    let MessageSendAnswer::Sent {
        thread, message, ..
    } = sends(&home, "k1", &said).await;
    home.carry().await;
    let read = lines([
        (1, "person: See this"),
        (3, "aqua: Hello."),
        (4, "Answered"),
    ]);
    assert_eq!(home.read(me(), thread).await, read);
    let kept = piece(&home, &person(me()), (thread, message, 0), None).await;
    assert_eq!(kept.unwrap().0, bytes);
}

/// A turn is told as much of its thread as it is at most, in the transaction
/// that says what it answers. That one has its time for it as well.
#[tokio::test]
async fn a_message_is_said_in_the_time_it_has_after_all_that_a_turn_is_told() {
    let answers = (0..=TOLD).map(|_| ended(&says("Hello.")));
    let script = answers.fold(Scripted::default(), Scripted::then);
    let home = served(script);
    let long = "All of this is told again. ".repeat(100);
    for nth in 0..=TOLD {
        sends(&home, &format!("k{nth}"), &json!({ "body": long })).await;
        home.carry().await;
    }
    assert_eq!(home.runs.started().len(), TOLD + 1);
}
