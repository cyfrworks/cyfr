// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What starts by itself, as its person, whoever sends to it and the worker
//! service each see it.

use std::time::Duration;

use arca::{Head, Lane};
use opus::ops::schedule::{Kind, Started as Starts, Trigger, TriggerState};
use opus::ops::{
    FeedHandlers, FeedSet, FeedSetAnswer, FeedValues, ScheduleDelete, ScheduleHandlers,
    ScheduleList, ScheduleListAnswer, ScheduleSet, ScheduleSetAnswer, WebhookCreate,
    WebhookCreateAnswer, WebhookHandlers,
};
use opus::testkit::Hosts;
use opus::{Origin, Received, RunEnd, RunState, SCHEDULE_FIRED};
use prima::locus::host_api::Callback;
use prima::task::Exit;
use prima::{Class, Refusal, StandingId, ThreadId};
use sanctum::testing::{FakeCustody, person, resident};
use sanctum::{GateRejection, RawCall, RawSubject};
use serde_json::{Value, json, value::to_raw_value};

use super::support::{Home, Reply, Runner, Worker, listed, value};

#[path = "triggers/hook.rs"]
mod hook;
#[path = "triggers/webhooks.rs"]
mod webhooks;

const NOWHERE: &str = "http://127.0.0.1:1";
const HTTP: &str = "r:local.http";
const MINUTE: u64 = 60_000;

/// A home on the worker service at `worker`, whose teller is `custody`.
async fn home(worker: &str, custody: FakeCustody) -> Home {
    let hosts = Hosts::default();
    Home::open(worker, NOWHERE, vec![], hosts, listed(&[]), custody).await
}

fn thread() -> ThreadId {
    ThreadId::mint(1, [4; 10])
}

/// One operation of Opus's by the home's first person, as the roster has it
/// answered, under a key or none.
macro_rules! asks {
    ($home:expr, $op:ty, $key:expr, $args:expr, $first:path, $again:path) => {{
        let call = RawCall {
            idem: Option::<&str>::map($key, str::to_owned),
            ..RawCall::new(to_raw_value(&$args).unwrap().into())
        };
        let (first, again) = ($home.opus.clone(), $home.opus.clone());
        let caller = person($home.me);
        let answered = $home.sanctum.gate().answer::<$op>(
            &caller,
            call,
            |call| Box::pin(async move { $first(&*first, call).await }),
            |call| Box::pin(async move { $again(&*again, call).await }),
        );
        let answered: Result<_, GateRejection> = answered.await;
        answered.map(|answer| serde_json::from_str(answer.get()).unwrap())
    }};
    ($home:expr, $op:ty, $args:expr, $first:path) => {{
        let call = RawCall::new(to_raw_value(&$args).unwrap().into());
        let first = $home.opus.clone();
        let caller = person($home.me);
        let answered = $home.sanctum.gate().answer::<$op>(
            &caller,
            call,
            |call| Box::pin(async move { $first(&*first, call).await }),
            |call| Box::pin(async move { sanctum::unrepeatable(call).await }),
        );
        let answered: Result<_, GateRejection> = answered.await;
        answered.map(|answer| serde_json::from_str(answer.get()).unwrap())
    }};
}

async fn sets(
    home: &Home,
    key: Option<&str>,
    args: Value,
) -> Result<(StandingId, Option<u64>), GateRejection> {
    let answer = asks!(
        home,
        ScheduleSet,
        key,
        args,
        ScheduleHandlers::set,
        ScheduleHandlers::set_repeat
    );
    answer.map(|ScheduleSetAnswer::Set { schedule, next }| (schedule, next))
}

async fn creates(
    home: &Home,
    key: Option<&str>,
    args: Value,
) -> Result<(StandingId, String), GateRejection> {
    let answer = asks!(
        home,
        WebhookCreate,
        key,
        args,
        WebhookHandlers::create,
        WebhookHandlers::create_repeat
    );
    answer.map(|WebhookCreateAnswer::Created { webhook, path }| (webhook, path))
}

async fn feeds(home: &Home, args: Value) -> Result<StandingId, GateRejection> {
    let answer = asks!(home, FeedSet, args, FeedHandlers::set);
    answer.map(|FeedSetAnswer::Set { feed, .. }| feed)
}

async fn lists(home: &Home, args: Value) -> (Vec<Trigger>, Option<StandingId>) {
    let answer = asks!(home, ScheduleList, args, ScheduleHandlers::list);
    let ScheduleListAnswer::Triggers { triggers, next } = answer.unwrap();
    (triggers, next)
}

async fn deletes(home: &Home, id: StandingId) -> Result<(), GateRejection> {
    let args = json!({ "trigger": id });
    let answer: Result<Value, _> = asks!(home, ScheduleDelete, args, ScheduleHandlers::delete);
    answer.map(|answer| assert_eq!(answer, json!({ "deleted": { "trigger": id } })))
}

/// Suspends the standing `id`, or gives it back, as its person does.
async fn suspends(home: &Home, id: StandingId, back: bool) {
    let (sanctum, athanor) = (home.sanctum.clone(), home.athanor);
    let done = home.sanctum.store().write(Lane::Control, move |tx| {
        let (grant, standings) = (arca::testkit::athanor(tx, athanor), sanctum.standings());
        if back {
            standings.reenable(tx, &grant, id, None)
        } else {
            standings.suspend(tx, &grant, id)
        }
    });
    done.await.unwrap();
}

/// Starts what looks for whatever is due, for as long as the test goes on.
/// It has looked once, and waits.
async fn drives(home: &Home) -> tokio::task::JoinHandle<Exit> {
    home.opus.start();
    let (canceller, driver) = home.tasks.take("opus.triggers").expect("Opus starts it");
    let mut driver = Box::pin(driver);
    let waits = std::future::poll_fn(|cx| std::task::Poll::Ready(driver.as_mut().poll(cx)));
    assert!(waits.await.is_pending());
    tokio::spawn(async move {
        let _held = canceller;
        driver.await
    })
}

/// Waits for something to be fired, for longer than the driver ever takes.
async fn fires(fired: &mut tokio::sync::watch::Receiver<u64>) {
    let changed = tokio::time::timeout(Duration::from_secs(60), fired.changed());
    changed.await.expect("it is fired").unwrap();
}

fn at(at: u64) -> Value {
    json!({ "at": at })
}

fn cron(expression: &str, zone: i64) -> Value {
    json!({ "cron": { "expression": expression, "zone": zone } })
}

fn note(when: Value) -> Value {
    let note = json!({ "thread": thread(), "note": "Good morning" });
    json!({ "title": "Say it", "when": when, "starts": { "thread": note } })
}

fn fetches(when: Value) -> Value {
    let input = json!({ "url": "https://example.com/" });
    let reagent = json!({ "entry": HTTP, "function": "api#fetch", "input": input });
    json!({ "title": "Fetch", "when": when, "starts": { "reagent": reagent } })
}

/// The driver waits for the first time there is, by the store's clock, and
/// looks again as soon as something is due earlier. Tokio's own time goes on
/// by itself here, and the store's does not.
#[tokio::test(start_paused = true)]
async fn what_is_due_is_fired_when_the_stores_clock_says_so() {
    let home = home(NOWHERE, FakeCustody::default()).await;
    let start = home.clock.now().0;
    let schedules = home.opus.schedules();
    assert_eq!(schedules.next_due().await, Ok(None));
    let _driver = drives(&home).await;
    let mut fired = home.sanctum.store().signal(Head::of(SCHEDULE_FIRED));
    let quiet = Duration::from_secs(10 * 60);

    // Set after it began to wait for nothing.
    let (late, next) = sets(&home, None, note(at(start + 50 * MINUTE)))
        .await
        .unwrap();
    assert_eq!(next, Some(start + 50 * MINUTE));
    // Two that are made at the same millisecond are listed in either order.
    home.clock.advance_ms(1);
    let (early, _) = sets(&home, None, note(at(start + MINUTE))).await.unwrap();
    let due = schedules.next_due().await.unwrap();
    assert_eq!(due.map(|due| due.0), Some(start + MINUTE));
    fired.mark_unchanged();
    assert!(tokio::time::timeout(quiet, fired.changed()).await.is_err());

    home.clock.advance_ms(MINUTE - 1);
    fires(&mut fired).await;
    let states = async || -> Vec<TriggerState> {
        let (listed, _) = lists(&home, json!({})).await;
        assert_eq!(
            listed.iter().map(|it| it.trigger).collect::<Vec<_>>(),
            [late, early]
        );
        listed.into_iter().map(|it| it.state).collect()
    };
    assert_eq!(states().await, [TriggerState::Active, TriggerState::Over]);
    assert!(tokio::time::timeout(quiet, fired.changed()).await.is_err());
    home.clock.advance_ms(49 * MINUTE);
    fires(&mut fired).await;
    assert_eq!(states().await, [TriggerState::Over; 2]);
}

/// One that was put off by a clock that was ahead is due in time once the
/// clock is set right, with nobody touching it.
#[tokio::test(start_paused = true)]
async fn a_clock_that_is_set_right_leaves_nothing_waiting_for_the_wrong_one() {
    let home = home(NOWHERE, FakeCustody::default()).await;
    let _driver = drives(&home).await;
    let mut fired = home.sanctum.store().signal(Head::of(SCHEDULE_FIRED));
    let hourly = note(cron("0 * * * *", 0));
    let (_, first) = sets(&home, None, hourly).await.unwrap();
    let next = async || {
        let due = home.opus.schedules().next_due().await.unwrap();
        due.map(|due| due.0)
    };
    let year = 365 * 24 * 60 * MINUTE;
    fired.mark_unchanged();
    home.clock.advance_ms(year);
    fires(&mut fired).await;
    assert!(next().await.unwrap() > first.unwrap() + year - 60 * MINUTE);
    home.clock.set_back_ms(year);
    // It looks at the clock every so often, and changes what it finds.
    let quiet = Duration::from_secs(60);
    assert!(tokio::time::timeout(quiet, fired.changed()).await.is_err());
    assert_eq!(next().await, first);
}

#[tokio::test]
async fn a_schedule_starts_its_reagent_for_its_person_each_time() {
    let mut worker = Worker::serve().await;
    let home = home(&worker.url, FakeCustody::default()).await;
    // Twenty past nine in the evening where it is eight hours later than in
    // UTC.
    let (id, next) = sets(&home, None, fetches(cron("20 21 * * *", 480)))
        .await
        .unwrap();
    let due = next.unwrap();
    assert_eq!(due % (24 * 60 * MINUTE), (13 * 60 + 20) * MINUTE);
    home.clock.advance_ms(due - home.clock.now().0);
    let driver = drives(&home).await;
    // What gives it out is an effect of the home's, which a test runs.
    let started = loop {
        home.tasks.settle().await;
        tokio::select! {
            biased;
            started = worker.started.recv() => break started.unwrap(),
            () = tokio::task::yield_now() => {}
        }
    };
    let input = r#"{"args":{"url":"https://example.com/"},"function":"api#fetch"}"#;
    assert_eq!(started.input, input);
    let (listed, _) = lists(&home, json!({})).await;
    let [schedule] = &listed[..] else {
        panic!("there is one");
    };
    let last = schedule.last.as_ref().unwrap();
    assert_eq!(
        (last.at, schedule.next),
        (due, Some(due + 24 * 60 * MINUTE))
    );
    assert_eq!(schedule.starts, Starts::Reagent(HTTP.parse_entry()));
    let run = home.run(last.run.unwrap()).await.unwrap();
    assert_eq!((run.origin, run.standing), (Origin::Schedule, Some(id)));
    assert!(
        started
            .assignment
            .attempt
            .execution_id
            .ends_with(&run.id.to_string())
    );

    // Ended, it starts nothing more, and what it started is stopped.
    deletes(&home, id).await.unwrap();
    assert_eq!(
        home.run(run.id).await.unwrap().state,
        RunState::Ended(RunEnd::Stopped)
    );
    assert_eq!(home.opus.schedules().next_due().await, Ok(None));
    assert_eq!(lists(&home, json!({})).await.0, []);
    let gone = deletes(&home, id).await.unwrap_err();
    assert_eq!(gone.class(), Class::NotFound);
    driver.abort();
}

trait ParseEntry {
    fn parse_entry(&self) -> prima::EntryRef;
}

impl ParseEntry for str {
    fn parse_entry(&self) -> prima::EntryRef {
        prima::EntryRef::parse(self).unwrap()
    }
}

#[tokio::test]
async fn a_schedule_is_changed_whole_and_goes_on_or_waits_as_it_is_told() {
    let home = home(NOWHERE, FakeCustody::default()).await;
    let first = note(cron("0 8 * * *", 0));
    let (id, next) = sets(&home, Some("k1"), first.clone()).await.unwrap();
    // The very same call again makes no other.
    assert_eq!(sets(&home, Some("k1"), first).await.unwrap(), (id, next));
    let change = |paused: Option<bool>| {
        let mut args = fetches(cron("30 9 * * *", 0));
        args["schedule"] = json!(id);
        if let Some(paused) = paused {
            args["paused"] = json!(paused);
        }
        args
    };
    let (same, _) = sets(&home, None, change(None)).await.unwrap();
    assert_eq!(same, id);
    let shown = async || {
        let (listed, _) = lists(&home, json!({ "kind": "schedule" })).await;
        let [it] = &listed[..] else {
            panic!("there is one");
        };
        (it.title.clone(), it.state, it.next)
    };
    let (title, state, next) = shown().await;
    assert_eq!((title.as_str(), state), ("Fetch", TriggerState::Active));
    assert_eq!(next.unwrap() % (24 * 60 * MINUTE), (9 * 60 + 30) * MINUTE);

    // Paused, it keeps its place and is due nothing. Set again without that,
    // it goes on.
    assert_eq!(
        sets(&home, None, change(Some(true))).await.unwrap(),
        (id, None)
    );
    assert_eq!(
        sets(&home, None, change(Some(true))).await.unwrap(),
        (id, None)
    );
    assert_eq!(
        shown().await,
        ("Fetch".to_owned(), TriggerState::Paused, None)
    );
    assert_eq!(home.opus.schedules().next_due().await, Ok(None));
    assert_eq!(
        sets(&home, None, change(Some(false))).await.unwrap(),
        (id, next)
    );
    // One its person paused elsewhere goes on the same way.
    suspends(&home, id, false).await;
    assert_eq!(sets(&home, None, change(None)).await.unwrap(), (id, next));
}

#[tokio::test]
async fn what_would_never_start_is_refused_as_it_is_set() {
    let home = home(NOWHERE, FakeCustody::default()).await;
    let now = home.clock.now().0;
    let mut elsewhere = note(cron("0 8 * * *", 0));
    elsewhere["schedule"] = json!(StandingId::mint(1, [1; 10]));
    let starting = |entry: &str, function: &str, input: Value| {
        let mut args = fetches(cron("0 8 * * *", 0));
        let reagent = json!({ "entry": entry, "function": function, "input": input });
        args["starts"] = json!({ "reagent": reagent });
        args
    };
    for (args, reason) in [
        (
            note(cron("every morning at eight", 0)),
            "schedule_unreadable",
        ),
        (note(cron("0 0 30 2 *", 0)), "schedule_never"),
        (note(at(now)), "schedule_never"),
        (elsewhere, "trigger_not_found"),
        (
            starting("r:local.gone", "api#fetch", json!({})),
            "entry_not_found",
        ),
        (starting(HTTP, "api#fetches", json!({})), "function_unknown"),
    ] {
        let refused = sets(&home, None, args).await.unwrap_err();
        assert_eq!(refused.refusal().reason.as_str(), reason);
    }
    assert_eq!(lists(&home, json!({})).await.0, []);
}

/// A feed that counts, which any function could be asked to be.
fn counts(name: &str) -> Value {
    let fields = json!({ "n": { "type": "integer" } });
    json!({
        "name": name,
        "label": "How many",
        "entry": HTTP,
        "function": "api#fetch",
        "input": { "url": "https://example.com/" },
        "shape": { "type": "object", "fields": fields, "required": ["n"] },
        "every_minutes": 15,
    })
}

#[tokio::test]
async fn a_feed_that_is_not_one_is_refused_where_it_is_wrong() {
    let home = home(NOWHERE, FakeCustody::default()).await;
    let with = |member: &str, value: Value| {
        let mut args = counts("many");
        args[member] = value;
        args
    };
    for (args, said) in [
        (
            with("name", json!("Many")),
            "At name, it is not a name it can have (name)",
        ),
        (
            with("every_minutes", json!(7)),
            "At every_minutes, it is none of those there are (enum)",
        ),
        (
            with("entry", json!("t:local.weather-lookup")),
            "At entry, it names no reagent, or one at a version (reference)",
        ),
        (
            with(
                "shape",
                json!({ "type": "object", "fields": { "n": { "type": "count" } } }),
            ),
            "At shape/fields/n/type, there is no such type (unknown_type)",
        ),
        (
            with("shape", json!({ "type": "list" })),
            "At shape/of, it is missing (required)",
        ),
    ] {
        let refused = feeds(&home, args).await.unwrap_err();
        assert_eq!(refused.class(), Class::InvalidArgument);
        let expected = format!("The feed was not set. {said}.");
        assert_eq!(refused.refusal().message, expected);
    }
    assert_eq!(home.opus.schedules().next_due().await, Ok(None));
}

/// A page is sent what each feed last returned, and each result as it comes:
/// from the function's own answer to the page, through a runner.
#[tokio::test]
async fn a_page_is_sent_each_result_a_feed_keeps() {
    let mut worker = Worker::serve().await;
    let home = home(&worker.url, FakeCustody::default()).await;
    resident(&home.sanctum, home.me).await;
    let feed = feeds(&home, counts("many")).await.unwrap();
    let driver = drives(&home).await;
    let (_canceller, keeping) = home.tasks.take("opus.feed").unwrap();
    let keeping = tokio::spawn(keeping);
    let subject = |args: Value| RawSubject(to_raw_value(&args).unwrap().into());
    let opens = async |args: Value, after| {
        let caller = person(home.me);
        let gate = home.sanctum.gate();
        let grant = gate.open::<FeedValues>(&caller, subject(args)).await;
        FeedHandlers::values(&*home.opus, grant.unwrap(), after)
            .await
            .unwrap()
    };
    let mut values = opens(json!({}), None).await;
    let mut another = opens(json!({ "name": "another" }), None).await;

    for (nth, n) in [(1, 7), (2, 8)] {
        let started = loop {
            home.tasks.settle().await;
            tokio::select! {
                biased;
                started = worker.started.recv() => break started.unwrap(),
                () = tokio::task::yield_now() => {}
            }
        };
        let mut runner = Runner::of(&home.opus, &started, "run_one");
        assert_eq!(runner.attach(&started).await, Reply::Ok(value("{}")));
        let outcome = format!(
            r#"{{"outcome":{{"attempt":"{}","execution_id":"{}","fence":1,"output":{{"n":{n}}},
            "status":"completed","uncertain":[]}}}}"#,
            runner.attempt.attempt, runner.attempt.execution_id
        );
        let closed = runner.call(Callback::Complete, &outcome).await;
        assert_eq!(closed.ok(), value(&format!(r#"{{"n":{n}}}"#)));
        let event = values.next().await.unwrap();
        assert_eq!(event.seq.0, nth);
        let sent = event.data;
        assert_eq!((sent.feed, sent.revision), (feed, nth));
        assert_eq!(
            (sent.name.as_str(), sent.label.as_str()),
            ("many", "How many")
        );
        assert_eq!(sent.at, home.clock.now().0);
        assert_eq!(
            sent.result.value(),
            &value(&format!(r#"{{"value":{{"n":{n}}}}}"#))
        );
        home.clock.advance_ms(15 * MINUTE);
    }
    // Whoever comes later is sent the last alone, and nothing they had.
    assert_eq!(opens(json!({}), None).await.next().await.unwrap().seq.0, 2);
    let quiet = Duration::from_millis(20);
    let mut had = opens(json!({}), Some(prima::Seq(2))).await;
    assert!(tokio::time::timeout(quiet, had.next()).await.is_err());
    assert!(tokio::time::timeout(quiet, another.next()).await.is_err());
    let (listed, _) = lists(&home, json!({})).await;
    assert_eq!(
        (listed[0].kind, listed[0].every_minutes),
        (Kind::Feed, Some(15))
    );
    assert_eq!(
        listed[0].starts,
        Starts::Reagent("r:local.http:2.0.4".parse_entry())
    );
    driver.abort();
    keeping.abort();
}

/// Schedules, webhooks and feeds are one list, in the order they were made,
/// a page at a time.
#[tokio::test]
async fn everything_that_starts_by_itself_is_listed_once() {
    let home = home(NOWHERE, FakeCustody::default()).await;
    let mut made = Vec::new();
    for n in 0..53 {
        home.clock.advance_ms(1);
        made.push(match n % 3 {
            0 => {
                sets(&home, None, note(cron("0 8 * * *", 0)))
                    .await
                    .unwrap()
                    .0
            }
            1 => feeds(&home, counts(&format!("many-{n}"))).await.unwrap(),
            _ => creates(&home, None, webhooks::noting()).await.unwrap().0,
        });
    }
    let (first, next) = lists(&home, json!({})).await;
    assert_eq!((first.len(), next), (50, Some(made[49])));
    let (rest, end) = lists(&home, json!({ "after": made[49] })).await;
    assert_eq!(end, None);
    let listed: Vec<_> = first.iter().chain(&rest).map(|it| it.trigger).collect();
    assert_eq!(listed, made);
    for (kind, of) in [("schedule", 0), ("feed", 1), ("webhook", 2)] {
        let (some, _) = lists(&home, json!({ "kind": kind })).await;
        let expected: Vec<_> = made.iter().skip(of).step_by(3).copied().collect();
        assert_eq!(
            some.iter().map(|it| it.trigger).collect::<Vec<_>>(),
            expected
        );
        assert!(some.iter().all(|it| it.state == TriggerState::Active));
        assert!(some.iter().all(|it| it.last.is_none()));
        // Nobody else has any.
        let other = sanctum::testing::people().seated[1];
        let call = RawCall::new(to_raw_value(&json!({ "kind": kind })).unwrap().into());
        let gate = home.sanctum.gate();
        let theirs = gate.admit::<ScheduleList>(&person(other), call).await;
        let theirs = ScheduleHandlers::list(&*home.opus, theirs.unwrap()).await;
        assert_eq!(
            theirs,
            Ok::<_, Refusal>(ScheduleListAnswer::Triggers {
                triggers: Vec::new(),
                next: None
            })
        );
    }
}
