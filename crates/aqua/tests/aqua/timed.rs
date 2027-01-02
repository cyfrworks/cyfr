// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person does in a home whose transactions have the time they have
//! where it is served, and not as long as they take: a statement that still
//! runs a quarter of a second after it began is stopped, and none is written
//! that is not at its end by two. Every other test of Aqua has a home that
//! lets them.

use std::time::Duration;

use opus::testkit::Scripted;
use sanctum::testing::person;
use serde_json::{Value, json};

use aqua::ops::MessageSendAnswer;

use super::assistant::{attached, piece};
use super::turns::{Home, ended, home, lines, me, says};

/// How many messages are said in a thread before the one that is asked of.
const BEFORE: usize = 24;
/// How much longer each statement of a slow home takes.
const SLOWER: Duration = Duration::from_millis(12);

/// A home whose transactions have the time they have where it is served.
fn served(script: Scripted) -> Home {
    let home = home(script);
    arca::testkit::keeps_time(home.sanctum.store());
    home
}

/// `me` says `said` under `key` while each statement of the home takes
/// `SLOWER` longer, and is answered at the first asking.
async fn says_slowly(home: &Home, key: &str, said: Value) -> MessageSendAnswer {
    let store = home.sanctum.store();
    arca::testkit::slows(store, SLOWER);
    let sent = home.send(&person(me()), key, said).await;
    arca::testkit::slows(store, Duration::ZERO);
    sent.unwrap()
}

/// A home that is slow all through takes a statement at a time longer, and
/// is at the end of saying a message later than the quarter second. It is
/// said at the first asking all the same, with what it attaches, and
/// answered once.
#[tokio::test]
async fn a_slow_home_says_its_first_message_at_the_first_asking() {
    let home = served(Scripted::default().then(ended(&says("Hello."))));
    let (bytes, file) = attached("cat.png", 900);
    let said = json!({ "body": "See this", "attachments": [file] });
    let MessageSendAnswer::Sent {
        thread, message, ..
    } = says_slowly(&home, "k1", said).await;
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

/// The same after much was said in the thread. The turn is then told what
/// was said before, by a statement of so many steps that SQLite looks at the
/// clock in it, later than a quarter second after the transaction began. A
/// statement has its time from when it begins itself, so that one is not
/// stopped.
#[tokio::test]
async fn a_slow_home_says_a_message_after_many_at_the_first_asking() {
    let answers = (0..=BEFORE).map(|_| ended(&says("Hello.")));
    let home = served(answers.fold(Scripted::default(), Scripted::then));
    let long = "All of this is told again. ".repeat(20);
    for nth in 0..BEFORE {
        let said = json!({ "body": long });
        let sent = home.send(&person(me()), &format!("k{nth}"), said).await;
        sent.unwrap();
        home.carry().await;
    }
    says_slowly(&home, "last", json!({ "body": "And now?" })).await;
    home.carry().await;
    assert_eq!(home.runs.started().len(), BEFORE + 1);
}
