// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a reagent asks its person leave for, and what becomes of a run that
//! asks where nobody is there.

use arca::ScopedTx;
use opus::Origin;
use opus::testkit::starts;
use prima::RunId;
use sanctum::testing::card_state;

use super::children::child;
use super::vectors::{Case, cases_of, wire};
use super::*;

pub(super) const ASKER: &str = "r:local.asker";

/// What the vectors' reagent asks for, of one that may start itself.
async fn holds_asker(home: &Home) {
    let declares = json!({
        "asks": ["delete_table", "delete_rows"],
        "caps": { "egress": { "domains": ["page.test"] } },
        "dependencies": { "static": ["r:local.asker:1.0.0"] },
    });
    home.holds_reagent("asker", declares).await;
}

fn asks(ask_no: u64, action: &str, summary: &str, operation: &str) -> String {
    let asked = json!({
        "action": action, "ask_no": ask_no, "operation": operation, "summary": summary,
    });
    asked.to_string()
}

fn drops(ask_no: u64, table: &str) -> String {
    let summary = format!("Drop the table {table}");
    asks(
        ask_no,
        "delete_table",
        &summary,
        &format!("DROP TABLE {table};"),
    )
}

fn case(name: &str) -> Case {
    let mut cases = cases_of("question_cases", Some("cases")).into_iter();
    cases.find(|case| case.name == name).unwrap()
}

async fn plays(runner: &mut Runner, name: &str) {
    let Case {
        callback,
        args,
        answer,
        ..
    } = case(name);
    let answered = wire(runner.call(callback, &args).await);
    assert_eq!(Some(answered), answer, "{name}");
}

const ALLOWED: &str = r#"{"answer":"allowed"}"#;
const DENIED: &str = r#"{"answer":"denied"}"#;
const INVALID: &str = r#"{"answer":{"none":"invalid"}}"#;

fn answer(what: &str) -> Reply {
    Reply::Ok(value(what))
}

#[tokio::test]
async fn an_ask_waits_for_its_person_and_is_paced_as_the_vectors_say() {
    // One ask of a card, and what a permission answers.
    let mut lines = vec![LineAnswer::Ask(card())];
    lines.extend(vec![LineAnswer::Allow; 60]);
    let (home, mut worker) = home(lines, FakeCustody::default()).await;
    holds_asker(&home).await;
    let (run, _, mut runner) = attached(&home, &mut worker, ASKER, "api#go").await;
    tokio::time::pause();
    plays(&mut runner, "opened").await;
    assert_eq!(home.run(run).await.unwrap().state, RunState::Parked(card()));
    plays(&mut runner, "keyed_replay").await;
    plays(&mut runner, "changed").await;
    let began = tokio::time::Instant::now();
    plays(&mut runner, "wait_timed_out").await;
    assert_eq!(began.elapsed().as_secs(), 20);
    plays(&mut runner, "invalid").await;
    let told = [value(r#"{"denied":"ask_undeclared"}"#)];
    assert_eq!(home.events(run).await, told);
    // Neither what was asked again nor what no manifest names is one of the
    // sixty a tree may ask in a minute.
    for ask_no in 101..160 {
        let asked = drops(ask_no, "t");
        let allowed = runner.call(Callback::QuestionAsk, &asked).await;
        assert_eq!(allowed, answer(ALLOWED), "{ask_no}");
    }
    home.clock.advance_ms(59_000);
    plays(&mut runner, "paced").await;
    home.clock.advance_ms(1_000);
    plays(&mut runner, "paced_admitted").await;
    home.settle(card(), true).await;
    plays(&mut runner, "allowed").await;
    assert_eq!(home.run(run).await.unwrap().state, RunState::Running);
}

/// Every case of the vectors is one that a test here plays.
#[test]
fn each_case_there_is_is_played() {
    let cases = cases_of("question_cases", Some("cases")).into_iter();
    let named: Vec<_> = cases.map(|case| case.name).collect();
    let played = [
        "opened",
        "keyed_replay",
        "changed",
        "paced",
        "paced_admitted",
        "unwatched",
        "invalid",
        "wait_timed_out",
        "allowed",
        "denied",
        "unavailable",
    ];
    assert_eq!(named, played);
}

/// It was there to be waited for, and cannot be read when something wakes
/// whoever waits: the disk is full.
#[tokio::test]
async fn an_answer_that_cannot_be_read_now_is_none() {
    let lines = vec![LineAnswer::Ask(card())];
    let (home, mut worker) = home(lines, FakeCustody::default()).await;
    holds_asker(&home).await;
    let (_, _, mut runner) = attached(&home, &mut worker, ASKER, "api#go").await;
    plays(&mut runner, "opened").await;
    let store = home.sanctum.store();
    let full = async {
        tokio::time::sleep(std::time::Duration::from_secs(1)).await;
        home.clock.leave_free(0);
        arca::testkit::look_at_disk(store);
        let athanor = home.athanor;
        let wakes = store.write(arca::Lane::Control, move |tx| {
            let grant = arca::testkit::athanor(tx, athanor);
            tx.athanor(&grant).signal(opus::RUN_EVENTS);
            Ok::<_, prima::Refusal>(())
        });
        wakes.await.unwrap();
    };
    tokio::time::pause();
    let began = tokio::time::Instant::now();
    tokio::join!(plays(&mut runner, "unavailable"), full);
    assert_eq!(began.elapsed().as_secs(), 1);
}

#[tokio::test]
async fn an_ask_its_person_denies_is_denied_however_often_it_is_asked() {
    let lines = vec![LineAnswer::Ask(card())];
    let (home, mut worker) = home(lines, FakeCustody::default()).await;
    holds_asker(&home).await;
    let (_, _, mut runner) = attached(&home, &mut worker, ASKER, "api#go").await;
    plays(&mut runner, "opened").await;
    home.settle(card(), false).await;
    plays(&mut runner, "denied").await;
    let again = case("opened").args;
    let again = runner.call(Callback::QuestionAsk, &again).await;
    assert_eq!(again, answer(DENIED));
    // Of a number nobody asked under there is nothing to wait for.
    let none = r#"{"ask_no":9,"max_wait_ms":20000}"#;
    let none = runner.call(Callback::QuestionWait, none).await;
    assert_eq!(none.refused().0, "lost");
}

/// A home that decides by its own rows, and hears of the cards its person
/// answers, whose person holds the reagent that asks.
pub(super) async fn live() -> (Home, Worker, sanctum::Caller) {
    let (home, worker, browser, told) = deaf().await;
    tokio::spawn(told);
    (home, worker, browser)
}

/// The same home, which hears of no answer before the last of these runs.
pub(super) async fn deaf() -> (
    Home,
    Worker,
    sanctum::Caller,
    impl Future<Output = ()> + Send,
) {
    let worker = Worker::serve();
    let hosts = Hosts::default();
    let (home, browser) = Home::open_live(&worker.runtime, hosts, listed(&[])).await;
    holds_asker(&home).await;
    home.opus.start();
    let (ends, told) = home.tasks.take("opus.card").expect("Opus hears of cards");
    let told = async move {
        told.await;
        drop(ends);
    };
    (home, worker, browser, told)
}

/// A run a schedule of its person's began, attached.
pub(super) async fn scheduled(home: &Home, worker: &mut Worker) -> (RunId, Runner) {
    let whose = (home.me, home.athanor);
    let run = starts(&home.opus, whose, Origin::Schedule, (ASKER, "api#go"));
    let run = run.await.unwrap();
    let started = worker.started.recv().await.unwrap();
    let mut runner = Runner::of(&home.opus, &started, "run_one");
    assert_eq!(runner.attach(&started).await, answer("{}"));
    (run, runner)
}

/// A run its person began from their browser, attached.
pub(super) async fn watched(
    home: &Home,
    worker: &mut Worker,
    browser: &sanctum::Caller,
) -> (RunId, Runner) {
    let run = home.start_as(browser, None, ASKER, "api#go", json!({}));
    let run = run.await.unwrap();
    let started = worker.started.recv().await.unwrap();
    let mut runner = Runner::of(&home.opus, &started, "run_one");
    assert_eq!(runner.attach(&started).await, answer("{}"));
    (run, runner)
}

/// The first card its person is shown, as it stands once it is left.
pub(super) async fn left(home: &Home, browser: &sanctum::Caller) -> sanctum::ops::system::Card {
    use sanctum::ops::{SystemCards, SystemHandlers};
    let every = serde_json::value::to_raw_value(&json!({})).unwrap();
    let every = sanctum::RawSubject(every.into());
    let shown = home.sanctum.gate().open::<SystemCards>(browser, every);
    let shown = SystemHandlers::cards(&*home.sanctum, shown.await.unwrap(), None);
    let mut shown = shown.await.unwrap();
    let left = async {
        loop {
            let card = shown.next().await.unwrap().data;
            if json!(card.state) == json!("left") {
                return card;
            }
        }
    };
    let wait = std::time::Duration::from_secs(5);
    tokio::time::timeout(wait, left)
        .await
        .expect("a card is left")
}

/// Whoever watches a run is shown on its card when the run is stopped.
#[tokio::test]
async fn a_card_of_a_run_says_when_the_run_is_stopped() {
    let (home, mut worker, browser) = live().await;
    let run = home.start_as(&browser, None, ASKER, "api#go", json!({}));
    let run = run.await.unwrap();
    let started = worker.started.recv().await.unwrap();
    let mut runner = Runner::of(&home.opus, &started, "run_one");
    assert_eq!(runner.attach(&started).await, answer("{}"));
    let asks = drops(1, "users");
    drop(runner.call(Callback::QuestionAsk, &asks).await);
    let RunState::Parked(card) = home.run(run).await.unwrap().state else {
        panic!("it waits at a card")
    };
    let card = crate::support::raised(&home.sanctum, &browser, card).await;
    assert_eq!(card.deadline, Some(started.assignment.deadline));
}

/// A card that ran out was answered by nobody. What waits at it is told that
/// there is no answer, and never a no: as the card expires, and however late it
/// asks.
#[tokio::test]
async fn a_card_that_ran_out_is_nobodys_no() {
    use sanctum::ops::{SystemCards, SystemHandlers};
    let (home, mut worker, _) = live().await;
    let behind = crate::support::now_ms() - home.clock.now().0;
    home.clock.advance_ms(behind);
    // That is longer than a session lasts.
    let browser = crate::support::signed_in(&home.sanctum).await.0;
    let run = home.start_as(&browser, None, ASKER, "api#go", json!({}));
    let run = run.await.unwrap();
    let started = worker.started.recv().await.unwrap();
    let mut runner = Runner::of(&home.opus, &started, "run_one");
    assert_eq!(runner.attach(&started).await, answer("{}"));
    drop(runner.call(Callback::QuestionAsk, &drops(1, "users")).await);
    let every = serde_json::value::to_raw_value(&json!({})).unwrap();
    let every = sanctum::RawSubject(every.into());
    let shown = home.sanctum.gate().open::<SystemCards>(&browser, every);
    let shown = SystemHandlers::cards(&*home.sanctum, shown.await.unwrap(), None);
    let mut shown = shown.await.unwrap();
    assert_eq!(json!(shown.next().await.unwrap().data.state), json!("open"));
    let none = r#"{"answer":{"none":"unavailable"}}"#;
    let wait = r#"{"ask_no":1,"max_wait_ms":2000}"#;
    let left = started.assignment.deadline - home.clock.now().0;
    let (waited, expired) = tokio::join!(runner.call(Callback::QuestionWait, wait), async {
        home.clock.advance_ms(left);
        shown.next().await.unwrap().data
    });
    assert_eq!(json!(expired.state), json!("expired"));
    assert_eq!(waited, answer(none));
    // Asked again it is told the same, and its run goes on until it is stopped.
    let again = runner.call(Callback::QuestionWait, wait).await;
    assert_eq!(again, answer(none));
    let state = home.run(run).await.unwrap().state;
    assert!(matches!(state, RunState::Parked(_)), "{state:?}");
}

#[tokio::test]
async fn a_run_nobody_watches_leaves_its_card_and_ends_where_it_asks() {
    let (home, mut worker, browser) = live().await;
    let (run, mut runner) = scheduled(&home, &mut worker).await;
    plays(&mut runner, "unwatched").await;
    assert_eq!(
        home.run(run).await.unwrap().state,
        RunState::Ended(RunEnd::Lapsed)
    );
    let card = left(&home, &browser).await;
    // Nothing is allowed once to a run that is over.
    let may: Vec<_> = card.verdicts.iter().map(|it| json!(it)).collect();
    assert_eq!(may, [json!("deny"), json!("allow_always")]);
    // It is over for its runner too.
    let again = runner.call(Callback::QuestionAsk, &drops(4, "more")).await;
    assert_eq!(again.refused().0, "ended");

    // Its person comes back to the card, and what they say of it reaches the
    // next run, and never the one that is over.
    let told = home.events(run).await;
    let at = (card.card, card.revision);
    super::answers(&home, &browser, at, "allow_always").await;
    assert_eq!(card_state(&home.sanctum, card.card).await, "settled");
    assert_eq!(
        home.run(run).await.unwrap().state,
        RunState::Ended(RunEnd::Lapsed)
    );
    assert_eq!(home.events(run).await, told);
    let (next, mut runner) = scheduled(&home, &mut worker).await;
    let again = case("unwatched").args;
    let allowed = runner.call(Callback::QuestionAsk, &again).await;
    assert_eq!(allowed, answer(ALLOWED));
    assert_eq!(home.run(next).await.unwrap().state, RunState::Running);
}

#[tokio::test]
async fn whatever_a_run_nobody_watches_asks_for_ends_it() {
    let (home, mut worker, browser) = live().await;
    let (run, mut runner) = scheduled(&home, &mut worker).await;
    let asked = runner
        .call(Callback::EgressPin, &pin(1, "https://page.test/"))
        .await;
    assert_eq!(
        asked.refused(),
        ("asked".to_owned(), r#"{"ask_no":1}"#.to_owned())
    );
    assert_eq!(
        home.run(run).await.unwrap().state,
        RunState::Ended(RunEnd::Lapsed)
    );
    let card = left(&home, &browser).await.card;
    assert_eq!(card_state(&home.sanctum, card).await, "left");
}

/// Nothing of a tree goes on without the answer: what a child asks ends what
/// a schedule began.
#[tokio::test]
async fn a_child_that_asks_where_nobody_is_there_ends_its_whole_tree() {
    let (home, mut worker, _browser) = live().await;
    let (root, mut above) = scheduled(&home, &mut worker).await;
    let (id, _, mut below) = child(&mut above, "ck_1", "r:local.asker:1.0.0").await;
    let (beside, _, mut other) = child(&mut above, "ck_2", "r:local.asker:1.0.0").await;
    plays(&mut below, "unwatched").await;
    for run in [root, id] {
        assert_eq!(
            home.run(run).await.unwrap().state,
            RunState::Ended(RunEnd::Lapsed)
        );
    }
    let state = home.run(beside).await.unwrap().state;
    assert!(matches!(state, RunState::Ended(_)), "{state:?}");
    for runner in [&mut above, &mut below, &mut other] {
        let again = runner.call(Callback::QuestionAsk, &drops(8, "t")).await;
        assert_eq!(again.refused().0, "ended");
    }
}

#[tokio::test]
async fn what_no_card_can_show_is_asked_of_nobody() {
    let (home, mut worker, browser) = live().await;
    let (run, mut runner) = watched(&home, &mut worker, &browser).await;
    let long = "x".repeat(5_000);
    let unseen = [
        ("", "DROP TABLE t;"),
        ("Drop t", ""),
        // A line that reads as another, and one that is not to be read.
        ("Drop \u{202e}t", "DROP TABLE t;"),
        ("Drop t", "DROP TABLE \u{202e}t;"),
        ("Drop t\nand nothing else", "DROP TABLE t;"),
        ("Drop t", long.as_str()),
    ];
    for (ask_no, (summary, operation)) in (1..).zip(unseen) {
        let asked = asks(ask_no, "delete_table", summary, operation);
        let answered = runner.call(Callback::QuestionAsk, &asked).await;
        assert_eq!(answered, answer(INVALID), "{ask_no}");
    }
    assert_eq!(home.run(run).await.unwrap().state, RunState::Running);
}

/// What is asked is bounded by what a reagent wrote, and not by what it takes to
/// spell that out.
#[tokio::test]
async fn an_ask_as_long_as_one_may_be_is_asked_whatever_is_in_it() {
    let (home, mut worker, browser) = live().await;
    let (run, mut runner) = watched(&home, &mut worker, &browser).await;
    let operation = format!("{}\\u{{61}}", "a".repeat(4_090));
    let asked = asks(1, "delete_rows", "Delete rows by name", &operation);
    let _ = runner.call(Callback::QuestionAsk, &asked).await;
    let state = home.run(run).await.unwrap().state;
    assert!(matches!(state, RunState::Parked(_)), "{state:?}");
}
