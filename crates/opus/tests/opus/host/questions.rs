// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a reagent asks its person leave for, and what becomes of a run that
//! asks where nobody is there.

use std::pin::pin;
use std::task::{Context, Poll, Waker};

use arca::ScopedTx;
use opus::Origin;
use opus::testkit::starts;
use prima::RunId;
use sanctum::testing::card_state;
use sanctum::{Event, Source};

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
/// whoever waits: the disk is full. Nobody can say then that nobody answered.
#[tokio::test]
async fn an_answer_that_cannot_be_read_now_is_not_one_that_nobody_gave() {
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
    let wait = case("unavailable").args;
    let (waited, ()) = tokio::join!(runner.call(Callback::QuestionWait, &wait), full);
    assert_eq!(waited.refused().0, "unavailable");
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

/// The cards its person is shown, from the first that waits.
async fn cards(
    home: &Home,
    browser: &sanctum::Caller,
) -> Source<Event<sanctum::ops::system::Card>> {
    use sanctum::ops::{SystemCards, SystemHandlers};
    let every = serde_json::value::to_raw_value(&json!({})).unwrap();
    let every = sanctum::RawSubject(every.into());
    let shown = home.sanctum.gate().open::<SystemCards>(browser, every);
    let shown = SystemHandlers::cards(&*home.sanctum, shown.await.unwrap(), None);
    shown.await.unwrap()
}

/// The cards that wait for its person now.
async fn waiting(home: &Home, browser: &sanctum::Caller) -> Vec<CardId> {
    let (mut shown, mut waiting) = (cards(home, browser).await, Vec::new());
    let mut now = Context::from_waker(Waker::noop());
    while let Poll::Ready(card) = pin!(shown.next()).poll(&mut now) {
        waiting.push(card.unwrap().data.card);
    }
    waiting
}

/// The first card its person is shown, as it stands once it is left.
pub(super) async fn left(home: &Home, browser: &sanctum::Caller) -> sanctum::ops::system::Card {
    let mut shown = cards(home, browser).await;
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

const NOBODY: &str = r#"{"answer":{"none":"unavailable"}}"#;

/// The card that `run` waits at, as its person is shown it.
async fn shown(home: &Home, browser: &sanctum::Caller, run: RunId) -> sanctum::ops::system::Card {
    let RunState::Parked(card) = home.run(run).await.unwrap().state else {
        panic!("it waits at a card")
    };
    crate::support::raised(&home.sanctum, browser, card).await
}

/// Renews `runner`'s lease each minute for `minutes` of the home's clock.
async fn passes(home: &Home, runner: &mut Runner, minutes: u64) {
    let renew = format!(r#"{{"attempts":["{}"]}}"#, runner.attempt.attempt);
    for _ in 0..minutes {
        home.clock.advance_ms(60_000);
        let renewed = runner.call(Callback::Renew, &renew).await;
        assert_eq!(renewed.kind(), "ok", "{renewed:?}");
    }
}

/// A run with half a minute of its own has its person asked for five, and its
/// card says that. It is over so much later than its own time as it may wait at
/// cards.
#[tokio::test]
async fn a_card_of_a_run_is_open_for_five_minutes_however_short_the_run_is() {
    let (home, mut worker, browser) = live().await;
    let began = home.clock.now().0;
    let run = home.start_as(&browser, None, ASKER, "api#go", json!({}));
    let run = run.await.unwrap();
    let started = worker.started.recv().await.unwrap();
    assert_eq!(started.assignment.timeout_ms, 30_000);
    let over = started.assignment.deadline - crate::support::now_ms();
    assert!((1_825_000..=1_830_000).contains(&over), "{over}");
    let mut runner = Runner::of(&home.opus, &started, "run_one");
    assert_eq!(runner.attach(&started).await, answer("{}"));
    drop(runner.call(Callback::QuestionAsk, &drops(1, "users")).await);
    let card = shown(&home, &browser, run).await;
    assert_eq!(card.deadline, Some(began + sanctum::WAITS_MS));
}

/// A card that ran out was answered by nobody, though no page is open to show
/// it: what waits at it is told that there is no answer, and never a no, however
/// late it asks. Its run goes on, and may ask anew.
#[tokio::test]
async fn a_card_that_ran_out_is_nobodys_no_though_nobody_has_a_page_open() {
    let (home, mut worker, browser) = live().await;
    home.sanctum.start();
    let (_ends, watches) = home.tasks.take("sanctum.cards").expect("cards end");
    tokio::spawn(watches);
    let (run, mut runner) = watched(&home, &mut worker, &browser).await;
    drop(runner.call(Callback::QuestionAsk, &drops(1, "users")).await);
    let page = super::pin(2, "https://page.test/");
    let asked = runner.call(Callback::EgressPin, &page).await;
    assert_eq!(asked.refused().0, "asked");
    passes(&home, &mut runner, 4).await;
    let short = |ask_no| format!(r#"{{"ask_no":{ask_no},"max_wait_ms":20}}"#);
    let waited = runner.call(Callback::QuestionWait, &short(1)).await;
    assert_eq!(waited, answer(r#"{"pending":true}"#));
    tokio::join!(plays(&mut runner, "unavailable"), async {
        home.clock.advance_ms(60_000);
    });
    let waited = runner.call(Callback::QuestionWait, &short(2)).await;
    assert_eq!(waited, answer(NOBODY));
    assert_eq!(home.run(run).await.unwrap().state, RunState::Running);

    // The same call again is answered the same. A new one is a new question.
    let again = runner.call(Callback::QuestionAsk, &drops(1, "users")).await;
    assert_eq!(again, answer(NOBODY));
    let again = runner.call(Callback::EgressPin, &page).await;
    assert_eq!(again.refused().0, "asked");
    let waited = runner.call(Callback::QuestionWait, &short(2)).await;
    assert_eq!(waited, answer(NOBODY));
    let anew = runner.call(Callback::QuestionAsk, &drops(3, "users")).await;
    assert_eq!(anew, answer(r#"{"pending":true}"#));
    let card = shown(&home, &browser, run).await;
    super::answers(&home, &browser, (card.card, card.revision), "allow_once").await;
    let wait = r#"{"ask_no":3,"max_wait_ms":20000}"#;
    let waited = runner.call(Callback::QuestionWait, wait).await;
    assert_eq!(waited, answer(ALLOWED));
}

/// Nobody is asked by a run that would be over before they had their five
/// minutes. It is told as if nobody had answered, and what is always allowed is
/// let on all the same.
#[tokio::test]
async fn a_run_asks_nobody_it_could_not_wait_for() {
    let (home, mut worker, _) = live().await;
    // By the home's clock the run has gone on for twenty-five minutes as it
    // begins: it is over in five and a half.
    let behind = crate::support::now_ms() - home.clock.now().0;
    home.clock.advance_ms(behind + 25 * 60_000);
    let browser = crate::support::signed_in(&home.sanctum).await.0;
    let (run, mut runner) = watched(&home, &mut worker, &browser).await;
    drop(runner.call(Callback::QuestionAsk, &drops(1, "users")).await);
    let card = shown(&home, &browser, run).await;
    super::answers(&home, &browser, (card.card, card.revision), "allow_always").await;
    home.clock.advance_ms(60_000);
    let late = asks(2, "delete_rows", "Delete 3 rows", "DELETE FROM users;");
    let late = runner.call(Callback::QuestionAsk, &late).await;
    assert_eq!(late, answer(NOBODY));
    let page = super::pin(3, "https://page.test/");
    let asked = runner.call(Callback::EgressPin, &page).await;
    assert_eq!(asked.refused().0, "asked");
    let wait = r#"{"ask_no":3,"max_wait_ms":20}"#;
    let waited = runner.call(Callback::QuestionWait, wait).await;
    assert_eq!(waited, answer(NOBODY));
    assert_eq!(home.run(run).await.unwrap().state, RunState::Running);
    let allowed = runner.call(Callback::QuestionAsk, &drops(4, "users")).await;
    assert_eq!(allowed, answer(ALLOWED));
}

/// What a turn starts is over with the turn, and so nobody is asked by it in the
/// last five minutes of that: not as the hour stood when the run began, but as it
/// stands when it asks. What was started elsewhere goes by its own time.
#[tokio::test]
async fn a_run_of_a_turn_asks_nobody_the_turn_could_not_wait_for() {
    use opus::testkit::{WaitsUntil, read_by, starts_in};
    let (home, mut worker, _) = live().await;
    let [mine, other] = [1, 2].map(|n| prima::ThreadId::mint(1, [n; 10]));
    let whose = (home.me, home.athanor);
    let now = home.clock.now().0;
    for (thread, left, asked) in [
        (Some(mine), sanctum::WAITS_MS, true),
        (Some(mine), sanctum::WAITS_MS - 1, false),
        (Some(other), 0, true),
        (None, 0, true),
    ] {
        let what = (ASKER, "api#go");
        let run = starts_in(&home.opus, whose, Origin::Interactive, what, thread);
        run.await.unwrap();
        let started = worker.started.recv().await.unwrap();
        let opus = read_by(&home.opus, WaitsUntil(mine, now + left));
        let mut runner = Runner::of(&opus, &started, "run_one");
        assert_eq!(runner.attach(&started).await, answer("{}"));
        let asks = runner.call(Callback::QuestionAsk, &drops(1, "users")).await;
        let expected = if asked { r#"{"pending":true}"# } else { NOBODY };
        assert_eq!(asks, answer(expected), "{thread:?} {left}");
    }
}

/// A run that returned nothing it was asked for says why, where that is that
/// its person did not allow what it asked last: what it worked with is gone
/// before whoever waits for it may have looked.
#[tokio::test]
async fn a_run_says_that_its_person_did_not_allow_what_it_asked_last() {
    use opus::NotAllowed::{Denied, Unanswered};
    let (home, mut worker, browser) = live().await;
    for (verdicts, why) in [
        (&["deny"][..], Some(Denied)),
        (&[""], Some(Unanswered)),
        (&["allow_once"], None),
        (&["deny", "allow_once"], None),
        (&["allow_once", "deny"], Some(Denied)),
        (&[], None),
    ] {
        let (run, mut runner) = watched(&home, &mut worker, &browser).await;
        for (at, verdict) in (1..).zip(verdicts) {
            drop(
                runner
                    .call(Callback::QuestionAsk, &drops(at, "users"))
                    .await,
            );
            let card = shown(&home, &browser, run).await;
            if verdict.is_empty() {
                home.unanswered(card.card).await;
            } else {
                super::answers(&home, &browser, (card.card, card.revision), verdict).await;
            }
            let wait = format!(r#"{{"ask_no":{at},"max_wait_ms":20000}}"#);
            drop(runner.call(Callback::QuestionWait, &wait).await);
        }
        let outcome = json!({ "outcome": {
            "attempt": runner.attempt.attempt, "execution_id": runner.attempt.execution_id,
            "fence": 1, "output": { "err": "No." }, "status": "completed", "uncertain": [],
        } });
        let outcome = outcome.to_string();
        runner.call(Callback::Complete, &outcome).await.ok();
        let (opus, athanor) = (home.opus.clone(), home.athanor);
        let read = home.sanctum.store().read(move |tx| {
            opus.runs()
                .not_allowed(&tx.athanor(&arca::testkit::athanor(tx, athanor)), run)
        });
        assert_eq!(read.await.unwrap(), why, "{verdicts:?}");
    }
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

    // The next one that asks the same ends there as well, and its person has the
    // one card.
    let (next, mut runner) = scheduled(&home, &mut worker).await;
    plays(&mut runner, "unwatched").await;
    let ended = home.run(next).await.unwrap().state;
    assert_eq!(ended, RunState::Ended(RunEnd::Lapsed));
    assert_eq!(waiting(&home, &browser).await, [card.card]);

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

/// A feed asks for what is new since a time, or writes the day's text to one
/// file: each run's call is another, and reads the same on a card.
#[tokio::test]
async fn runs_nobody_watches_leave_one_card_for_what_reads_the_same() {
    let (home, mut worker, browser) = live().await;
    let storage = json!({ "paths": ["data/notes/"], "actions": ["read", "write"] });
    let declares = json!({ "caps": { "storage": storage } });
    home.holds_reagent("writer", declares).await;
    for at in 1..=3 {
        let (_, mut runner) = scheduled(&home, &mut worker).await;
        let page = format!("https://page.test/news?since={at}");
        let asked = runner.call(Callback::EgressPin, &pin(at, &page)).await;
        assert_eq!(asked.refused().0, "asked");
        assert_eq!(waiting(&home, &browser).await.len(), 1, "page {at}");
    }
    for at in 1..=3 {
        let whose = (home.me, home.athanor);
        let writes = ("r:local.writer", "api#go");
        let run = starts(&home.opus, whose, Origin::Schedule, writes);
        run.await.unwrap();
        let started = worker.started.recv().await.unwrap();
        let mut runner = Runner::of(&home.opus, &started, "run_one");
        assert_eq!(runner.attach(&started).await, answer("{}"));
        let text = prima::b64::encode(format!("day {at}").as_bytes());
        let args = json!({
            "action": "write", "ask_no": at, "path": "data/notes/today.txt", "content": text,
        });
        let asked = runner.call(Callback::Storage, &args.to_string()).await;
        assert_eq!(asked.refused().0, "asked");
        assert_eq!(waiting(&home, &browser).await.len(), 2, "text {at}");
    }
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
