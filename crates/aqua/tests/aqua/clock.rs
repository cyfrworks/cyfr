// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person's Aqua is told of the time: when each message was sent, by
//! the clock it was sent by.

use opus::ops::{ScheduleHandlers, ScheduleSet, ScheduleSetAnswer};
use opus::testkit::Scripted;
use prima::{EntryId, ThreadId};
use sanctum::authority::StandingKind;
use sanctum::testing::{self, person};
use serde_json::{Value, json};

use super::assistant::{admitted, fires, fires_unheard, hears, schedule, schedules, workspace};
use super::program::thinking;
use super::turns::{Home, ended, home, home_with, me, says};

/// When a test's clock starts, by a clock eight hours ahead of UTC, by one
/// three and a half behind it, and in UTC where nobody's is known.
const AHEAD: &str =
    "Sent on Sunday, 13 September 2026, 21:14 at UTC+08:00, by your person's clock.";
const BEHIND: &str = "Sent on Sunday, 13 September 2026, 09:44 at UTC-03:30, by the clock that \
                      this schedule goes by. Your person's own clock is not known here.";
const UNKNOWN: &str = "Sent on Sunday, 13 September 2026, 13:14 at UTC+00:00. Your person's own \
                       clock is not known here.";

const DAY_MS: u64 = 24 * 60 * 60 * 1_000;

/// What the brain that was asked last was told, message by message.
fn told(home: &Home) -> Vec<Value> {
    let asked = home.asked_for(prima::model::CHAT).pop().unwrap();
    asked["request"]["messages"].as_array().unwrap().clone()
}

/// The texts of one of them.
fn texts(message: &Value) -> Vec<&str> {
    let blocks = message["content"].as_array().unwrap().iter();
    blocks.map(|it| it["text"].as_str().unwrap()).collect()
}

/// The time stands beside the question it is of, and stays as it was said: the
/// turn after it is told all that was told before in the same words, from the
/// first on.
#[tokio::test]
async fn a_turn_is_told_when_its_question_was_sent_and_the_next_the_same_of_it() {
    let script = Scripted::default()
        .then(ended(&says("Good evening.")))
        .then(ended(&says("Still evening.")));
    let home = home(script);
    let me = person(me());
    let asks = json!({ "body": "What day is it?", "zone": 480 });
    home.send(&me, "k1", asks).await.unwrap();
    home.carry().await;
    let first = told(&home);
    assert_eq!(first.len(), 1);
    assert_eq!(texts(&first[0]), ["What day is it?", AHEAD]);

    // From a script, which says of no clock.
    home.send(&me, "k2", json!({ "body": "And now?" }))
        .await
        .unwrap();
    home.carry().await;
    let next = told(&home);
    assert_eq!(next[0], first[0]);
    assert_eq!(texts(&next[1]), ["Good evening."]);
    assert_eq!(texts(&next[2]), ["And now?", UNKNOWN]);
}

/// A program is told it beside what it is asked, and in what it did not hear.
#[tokio::test]
async fn a_program_is_told_when_what_it_reads_was_sent() {
    let (home, program, _service) = thinking(|_| None).await;
    let me = person(me());
    for (key, body) in [("k1", "One."), ("k2", "Two."), ("k3", "Three.")] {
        let asks = json!({ "body": body, "zone": 480 });
        home.send(&me, key, asks).await.unwrap();
    }
    home.carry().await;
    let posts = program.heard("post");
    let of = |blocks: &str| -> Vec<Value> {
        let blocks = posts[1][blocks].as_array().unwrap().iter();
        blocks.map(|it| it["text"].clone()).collect()
    };
    assert_eq!(of("content"), ["Three.", AHEAD]);
    assert_eq!(
        of("context"),
        [format!("Your person said:\nTwo.\n\n{AHEAD}")]
    );
}

/// A schedule goes by a clock of its own, and what it says is told by that.
#[tokio::test]
async fn what_a_schedule_says_is_told_by_the_clock_it_goes_by() {
    let at = json!({ "at": 4_102_444_800_000_u64 });
    let every = json!({ "cron": { "expression": "44 9 * * *", "zone": -210 } });
    for (when, sent) in [(every, BEHIND), (at, UNKNOWN)] {
        let home = home(Scripted::default().then(ended(&says("Good morning to you."))));
        testing::resident(&home.sanctum, me()).await;
        let starts = json!({ "thread": workspace(&home).await, "note": "Good morning" });
        let set = json!({ "title": "Say it", "when": when, "starts": { "thread": starts } });
        let call = admitted::<ScheduleSet>(&home, me(), "sch", &set).await;
        let ScheduleSetAnswer::Set { schedule, .. } = home.opus.set(call).await.unwrap() else {
            panic!("it is set")
        };
        fires(&home, schedule, 1).await;
        home.carry().await;
        assert_eq!(texts(&told(&home)[0]), ["Good morning", sent]);
    }
}

/// What a chat or a script says of a clock counts for nothing: it is not its
/// person's, and Aqua is told that theirs is not known.
#[tokio::test]
async fn what_speaks_for_a_person_tells_nothing_of_their_clock() {
    let home = home(Scripted::default().then(ended(&says("Hello."))));
    testing::resident(&home.sanctum, me()).await;
    let made = testing::Made {
        number: 1,
        kind: StandingKind::Channel,
        by_token: true,
        suspended: None,
        revoked: false,
    };
    let script = testing::stands(&home.sanctum, me(), EntryId::mint(1, [1; 10]), made).await;
    let asks = json!({ "body": "Hi", "zone": 480 });
    let script = testing::channel(script, me());
    home.send(&script, "k1", asks).await.unwrap();
    home.carry().await;
    assert_eq!(texts(&told(&home)[0]), ["Hi", UNKNOWN]);
}

/// A home whose clock is a day before the one a test begins on, on which its
/// person's session is not over yet.
async fn a_day_before() -> (Home, arca::testkit::Clock) {
    let clock = arca::testkit::clock();
    clock.set_back_ms(DAY_MS);
    let parts = testing::Parts {
        clock: clock.clone(),
        ..testing::Parts::default()
    };
    let answers = (0..4).fold(Scripted::default(), |script, _| {
        script.then(ended(&says("Good morning to you.")))
    });
    let home = home_with(answers, parts, None);
    testing::resident(&home.sanctum, me()).await;
    (home, clock)
}

/// What is said in `thread`.
async fn said(home: &Home, thread: ThreadId) -> Vec<String> {
    let read = home.read(me(), thread).await.into_iter();
    read.map(|(_, said)| said).collect()
}

/// What was set for Today is said in the thread of the day it comes, which is
/// made where nobody said anything in it yet. What names a thread is said there.
#[tokio::test]
async fn a_note_for_today_is_said_in_the_thread_of_the_day_it_comes() {
    let (home, clock) = a_day_before().await;
    let first = home.say("k1", "Remind me every morning").await;
    home.carry().await;
    let work = workspace(&home).await;
    let mornings = schedules(&home, json!({ "note": "Water the plants" })).await;
    let works = schedule(&home, work, "Look at the build").await;

    clock.advance_ms(DAY_MS);
    for schedule in [mornings, works] {
        fires(&home, schedule, 1).await;
        home.carry().await;
    }
    let next = home.say("k2", "Done").await;
    assert_ne!(next, first);
    let note = "home: Water the plants".to_owned();
    assert!(!said(&home, first).await.contains(&note));
    assert_eq!(said(&home, next).await[0], note);
    assert_eq!(said(&home, work).await[0], "home: Look at the build");
}

/// What fired just before midnight and is heard of after it is of the day it
/// fired, and is told by the time it did.
#[tokio::test]
async fn a_note_that_is_heard_of_after_midnight_is_of_the_day_it_fired() {
    let (home, clock) = a_day_before().await;
    let first = home.say("k1", "Hi").await;
    home.carry().await;
    let nights = schedules(&home, json!({ "note": "Good night" })).await;
    clock.advance_ms(DAY_MS - clock.now().0 % DAY_MS - 10_000);
    fires_unheard(&home, nights, 1).await;
    clock.advance_ms(20_000);
    hears(&home, "aqua.wake").await;
    home.carry().await;
    let day = said(&home, first).await;
    assert!(day.contains(&"home: Good night".to_owned()), "{day:?}");
    let fired = "Sent on Saturday, 12 September 2026, 23:59 at UTC+00:00. Your person's own \
                 clock is not known here.";
    assert_eq!(texts(told(&home).last().unwrap()), ["Good night", fired]);
}
