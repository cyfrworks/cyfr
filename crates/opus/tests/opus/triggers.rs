// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What starts by itself, as its person, whoever sends to it and the worker
//! service each see it.

use std::time::Duration;

use arca::{Head, Lane};
use opus::ops::feed::{Feed, FeedState};
use opus::ops::schedule::{Schedule, ScheduleState, Started};
use opus::ops::webhook::{Webhook, WebhookState};
use opus::ops::{
    FeedDelete, FeedHandlers, FeedInspect, FeedList, FeedListAnswer, FeedSet, FeedSetAnswer,
    FeedValues, ScheduleDelete, ScheduleHandlers, ScheduleInspect, ScheduleList,
    ScheduleListAnswer, ScheduleSet, ScheduleSetAnswer, WebhookCreate, WebhookCreateAnswer,
    WebhookDelete, WebhookHandlers, WebhookList, WebhookListAnswer,
};
use opus::testkit::Hosts;
use opus::{Origin, Received, RunEnd, RunState, SCHEDULE_FIRED};
use prima::locus::host_api::Callback;
use prima::task::Exit;
use prima::{Class, Refusal, StandingId, ThreadId};
use sanctum::testing::{FakeCustody, person, resident};
use sanctum::{Caller, GateRejection, RawCall, RawSubject};
use serde_json::{Value, json, value::to_raw_value};

use super::support::{Home, Reply, Runner, Runtime, Worker, listed, value};

#[path = "triggers/hook.rs"]
mod hook;
#[path = "triggers/limits.rs"]
mod limits;
#[path = "triggers/webhooks.rs"]
mod webhooks;

const HTTP: &str = "r:local.http";
const MINUTE: u64 = 60_000;

/// A home on the Locus whose runtime is `runtime`, and whose teller is
/// `custody`.
async fn home(runtime: &Runtime, custody: FakeCustody) -> Home {
    let hosts = Hosts::default();
    Home::open(runtime, vec![], hosts, listed(&[]), custody).await
}

fn thread() -> ThreadId {
    ThreadId::mint(1, [4; 10])
}

/// The home's first person, signed in.
fn me(home: &Home) -> Caller {
    person(home.me)
}

/// One operation of Opus's by whoever asks, as the roster has it answered,
/// under a key or none.
macro_rules! asks {
    ($home:expr, $who:expr, $op:ty, $key:expr, $args:expr, $first:path, $again:path) => {{
        let call = RawCall {
            idem: Option::<&str>::map($key, str::to_owned),
            ..RawCall::new(to_raw_value(&$args).unwrap().into())
        };
        let (first, again) = ($home.opus.clone(), $home.opus.clone());
        let who: &Caller = $who;
        let answered = $home.sanctum.gate().answer::<$op>(
            who,
            call,
            |call| Box::pin(async move { $first(&*first, call).await }),
            |call| Box::pin(async move { $again(&*again, call).await }),
        );
        let answered: Result<_, GateRejection> = answered.await;
        answered.map(|answer| serde_json::from_str(answer.get()).unwrap())
    }};
    ($home:expr, $who:expr, $op:ty, $args:expr, $first:path) => {{
        let call = RawCall::new(to_raw_value(&$args).unwrap().into());
        let first = $home.opus.clone();
        let who: &Caller = $who;
        let answered = $home.sanctum.gate().answer::<$op>(
            who,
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
    sets_by(home, &me(home), key, args).await
}

/// What a change of the schedule or the feed `of` begins from, as `set` takes
/// it: all that is said of it, and the revision it is seen at.
async fn inspected(home: &Home, of: Value) -> Result<Value, GateRejection> {
    let whole: Value = if of.get("schedule").is_some() {
        asks!(
            home,
            &me(home),
            ScheduleInspect,
            of,
            ScheduleHandlers::inspect
        )?
    } else {
        asks!(home, &me(home), FeedInspect, of, FeedHandlers::inspect)?
    };
    let (_, mut args) = whole
        .as_object()
        .unwrap()
        .clone()
        .into_iter()
        .next()
        .unwrap();
    let said = args.as_object_mut().unwrap();
    let (seen, state) = (said.remove("revision"), said.remove("state"));
    said.remove("feed");
    said.insert("seen".to_owned(), seen.unwrap());
    said.insert("paused".to_owned(), json!(state == Some(json!("paused"))));
    Ok(args)
}

/// Sets one, as its person does who has just looked at the one there is.
async fn sets_by(
    home: &Home,
    who: &Caller,
    key: Option<&str>,
    mut args: Value,
) -> Result<(StandingId, Option<u64>), GateRejection> {
    if let Some(id) = args.get("schedule").filter(|_| args.get("seen").is_none()) {
        let is = inspected(home, json!({ "schedule": id })).await;
        args["seen"] = is.map_or(json!(1), |is| is["seen"].clone());
    }
    let answer = asks!(
        home,
        who,
        ScheduleSet,
        key,
        args,
        ScheduleHandlers::set,
        ScheduleHandlers::set_repeat
    );
    answer.map(|answer| match answer {
        ScheduleSetAnswer::Set { schedule, next, .. } => (schedule, next),
        ScheduleSetAnswer::Asked { card } => panic!("{card} is asked"),
    })
}

async fn creates(
    home: &Home,
    key: Option<&str>,
    args: Value,
) -> Result<(StandingId, String), GateRejection> {
    let answer = asks!(
        home,
        &me(home),
        WebhookCreate,
        key,
        args,
        WebhookHandlers::create,
        WebhookHandlers::create_repeat
    );
    answer.map(|WebhookCreateAnswer::Created { webhook, path }| (webhook, path))
}

async fn feeds(home: &Home, args: Value) -> Result<StandingId, GateRejection> {
    feeds_by(home, &me(home), args).await
}

async fn feeds_by(home: &Home, who: &Caller, args: Value) -> Result<StandingId, GateRejection> {
    let answer = asks!(home, who, FeedSet, args, FeedHandlers::set);
    answer.map(|answer| match answer {
        FeedSetAnswer::Set { feed, .. } => feed,
        FeedSetAnswer::Asked { card } => panic!("{card} is asked"),
    })
}

async fn schedules_of(home: &Home, args: Value) -> (Vec<Schedule>, Option<StandingId>) {
    let answer = asks!(home, &me(home), ScheduleList, args, ScheduleHandlers::list);
    let ScheduleListAnswer::Schedules { schedules, next } = answer.unwrap();
    (schedules, next)
}

async fn webhooks_of(home: &Home, args: Value) -> (Vec<Webhook>, Option<StandingId>) {
    let answer = asks!(home, &me(home), WebhookList, args, WebhookHandlers::list);
    let WebhookListAnswer::Webhooks { webhooks, next } = answer.unwrap();
    (webhooks, next)
}

async fn feeds_of(home: &Home, args: Value) -> (Vec<Feed>, Option<String>) {
    let answer = asks!(home, &me(home), FeedList, args, FeedHandlers::list);
    let FeedListAnswer::Feeds { feeds, next } = answer.unwrap();
    (feeds, next)
}

/// Ends one of a kind, and says it was that one.
macro_rules! deletes {
    ($home:expr, $op:ty, $handler:path, $args:expr) => {{
        let args: Value = $args;
        let answer: Result<Value, _> = asks!($home, &me($home), $op, args, $handler);
        answer.map(|answer| assert_eq!(answer, json!({ "deleted": args })))
    }};
}

async fn ends_schedule(home: &Home, id: StandingId) -> Result<(), GateRejection> {
    let args = json!({ "schedule": id });
    deletes!(home, ScheduleDelete, ScheduleHandlers::delete, args)
}

async fn ends_webhook(home: &Home, id: StandingId) -> Result<(), GateRejection> {
    let args = json!({ "webhook": id });
    deletes!(home, WebhookDelete, WebhookHandlers::delete, args)
}

async fn ends_feed(home: &Home, name: &str) -> Result<(), GateRejection> {
    let is = inspected(home, json!({ "name": name })).await;
    let args = json!({ "name": name, "seen": is.map_or(json!(1), |is| is["seen"].clone()) });
    let answer = asks!(home, &me(home), FeedDelete, args, FeedHandlers::delete);
    answer.map(|answer: Value| assert_eq!(answer, json!({ "deleted": { "name": name } })))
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
    let home = home(&Runtime::nowhere(), FakeCustody::default()).await;
    let start = home.clock.now().0;
    let schedules = home.opus.schedules();
    assert_eq!(schedules.next_due().await, Ok(None));
    let rests = async || (home.opus.is_busy().await, home.opus.next_wake().await);
    assert_eq!(rests().await, (Ok(false), Ok(None)));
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
    assert_eq!(rests().await, (Ok(false), Ok(due)));
    fired.mark_unchanged();
    assert!(tokio::time::timeout(quiet, fired.changed()).await.is_err());

    home.clock.advance_ms(MINUTE - 1);
    // It is due, and nothing says that it was begun.
    assert_eq!(rests().await, (Ok(true), Ok(due)));
    fires(&mut fired).await;
    assert_eq!(rests().await.0, Ok(false));
    let states = async || -> Vec<ScheduleState> {
        let (listed, _) = schedules_of(&home, json!({})).await;
        assert_eq!(
            listed.iter().map(|it| it.schedule).collect::<Vec<_>>(),
            [late, early]
        );
        listed.into_iter().map(|it| it.state).collect()
    };
    assert_eq!(states().await, [ScheduleState::Active, ScheduleState::Over]);
    assert!(tokio::time::timeout(quiet, fired.changed()).await.is_err());
    home.clock.advance_ms(49 * MINUTE);
    fires(&mut fired).await;
    assert_eq!(states().await, [ScheduleState::Over; 2]);
    assert_eq!(rests().await, (Ok(false), Ok(None)));
}

/// One that was put off by a clock that was ahead is due in time once the
/// clock is set right, with nobody touching it.
#[tokio::test(start_paused = true)]
async fn a_clock_that_is_set_right_leaves_nothing_waiting_for_the_wrong_one() {
    let home = home(&Runtime::nowhere(), FakeCustody::default()).await;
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
    // It looks at the clock every so often, and changes what it finds. The
    // first time of all was fired as the clock went ahead.
    let quiet = Duration::from_secs(60);
    assert!(tokio::time::timeout(quiet, fired.changed()).await.is_err());
    assert_eq!(next().await, first.map(|first| first + 60 * MINUTE));
}

#[tokio::test]
async fn a_schedule_starts_its_reagent_for_its_person_each_time() {
    let mut worker = Worker::serve();
    let home = home(&worker.runtime, FakeCustody::default()).await;
    resident(&home.sanctum, home.me).await;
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
    let (listed, _) = schedules_of(&home, json!({})).await;
    let [schedule] = &listed[..] else {
        panic!("there is one");
    };
    let last = schedule.last.as_ref().unwrap();
    assert_eq!(
        (last.at, schedule.next),
        (due, Some(due + 24 * 60 * MINUTE))
    );
    assert_eq!(schedule.starts, Started::Reagent(HTTP.parse_entry()));
    let run = home.run(last.run.unwrap()).await.unwrap();
    assert_eq!((run.origin, run.standing), (Origin::Schedule, Some(id)));
    // It goes on, and is next due tomorrow.
    assert_eq!(home.opus.is_busy().await, Ok(true));
    let next = home.opus.next_wake().await.unwrap();
    assert_eq!(next.map(|next| next.0), schedule.next);
    assert!(
        started
            .assignment
            .attempt
            .execution_id
            .ends_with(&run.id.to_string())
    );

    // Ended, it starts nothing more. What it started is stopped as soon as
    // that is heard of, and its worker service is told.
    let (_canceller, ending) = home.tasks.take("opus.standing").unwrap();
    let ending = tokio::spawn(ending);
    let mut ended = home.sanctum.store().signal(opus::RUN_ENDED);
    ended.mark_unchanged();
    ends_schedule(&home, id).await.unwrap();
    ended.changed().await.unwrap();
    assert_eq!(
        home.run(run.id).await.unwrap().state,
        RunState::Ended(RunEnd::Stopped)
    );
    ending.abort();
    assert_eq!(home.opus.is_busy().await, Ok(false));
    assert_eq!(home.opus.next_wake().await, Ok(None));
    assert_eq!(home.opus.schedules().next_due().await, Ok(None));
    assert_eq!(schedules_of(&home, json!({})).await.0, []);
    let gone = ends_schedule(&home, id).await.unwrap_err();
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
    let home = home(&Runtime::nowhere(), FakeCustody::default()).await;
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
        let (listed, _) = schedules_of(&home, json!({})).await;
        let [it] = &listed[..] else {
            panic!("there is one");
        };
        (it.title.clone(), it.state, it.next)
    };
    let (title, state, next) = shown().await;
    assert_eq!((title.as_str(), state), ("Fetch", ScheduleState::Active));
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
        ("Fetch".to_owned(), ScheduleState::Paused, None)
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

fn reason<T: std::fmt::Debug>(refused: Result<T, GateRejection>) -> String {
    refused.unwrap_err().refusal().reason.as_str().to_owned()
}

/// What its person reads of a schedule is all there is to set of it, and goes
/// back as it was read: one part is changed and nothing else is, and it stays
/// paused or goes on as it did. A form that was opened before any change since,
/// a pause among them, changes nothing.
#[tokio::test]
async fn a_schedule_is_changed_from_what_it_is_and_by_no_form_that_is_older() {
    let home = home(&Runtime::nowhere(), FakeCustody::default()).await;
    for first in [note(cron("0 8 * * *", 480)), fetches(cron("0 8 * * *", 0))] {
        let (id, next) = sets(&home, None, first.clone()).await.unwrap();
        let reads = async || inspected(&home, json!({ "schedule": id })).await.unwrap();
        let is = reads().await;
        for part in ["title", "when", "starts"] {
            assert_eq!(is[part], first[part]);
        }
        assert_eq!(is["paused"], json!(false));
        assert_eq!(sets(&home, None, is.clone()).await.unwrap(), (id, next));
        assert_eq!(reads().await, is, "the same is no change");

        let mut pauses = is.clone();
        pauses["paused"] = json!(true);
        assert_eq!(sets(&home, None, pauses.clone()).await.unwrap(), (id, None));
        let paused = reads().await;
        assert!(paused["seen"].as_u64() > is["seen"].as_u64());
        // The first form would have it go on, and under another name.
        let mut old = is.clone();
        assert_eq!(
            reason(sets(&home, None, old.clone()).await),
            "schedule_changed"
        );
        old["title"] = json!("Older");
        assert_eq!(
            reason(sets(&home, None, old.clone()).await),
            "schedule_changed"
        );
        assert_eq!(reads().await, paused);

        // One that is paused is called something else and stays so.
        let mut titled = paused.clone();
        titled["title"] = json!("Evenings");
        assert_eq!(sets(&home, None, titled).await.unwrap(), (id, None));
        let mut goes_on = reads().await;
        assert_eq!(
            (&goes_on["title"], &goes_on["paused"]),
            (&json!("Evenings"), &json!(true))
        );
        assert_eq!(goes_on["starts"], first["starts"]);
        goes_on["paused"] = json!(false);
        assert_eq!(sets(&home, None, goes_on).await.unwrap(), (id, next));

        ends_schedule(&home, id).await.unwrap();
        assert_eq!(reason(sets(&home, None, old).await), "schedule_not_found");
        assert_eq!(schedules_of(&home, json!({})).await.0, []);
    }
    let (id, _) = sets(&home, None, note(cron("0 8 * * *", 0))).await.unwrap();
    for half in [json!({ "seen": 1 }), json!({ "schedule": id })] {
        let mut args = note(cron("0 8 * * *", 0));
        args.as_object_mut()
            .unwrap()
            .extend(half.as_object().unwrap().clone());
        let set = asks!(&home, &me(&home), ScheduleSet, args, ScheduleHandlers::set);
        assert_eq!(reason::<Value>(set), "schedule_unseen");
    }
}

/// The same of a feed. One that was ended and made again under its name is
/// another: whoever looked at the first neither changes nor ends it.
#[tokio::test]
async fn a_feed_is_changed_from_what_it_is_and_by_no_form_that_is_older() {
    let home = home(&Runtime::nowhere(), FakeCustody::default()).await;
    let named = || json!({ "name": "many" });
    let reads = async || inspected(&home, named()).await.unwrap();
    let deletes = async |seen: &Value| {
        let args = json!({ "name": "many", "seen": seen });
        let deleted = asks!(&home, &me(&home), FeedDelete, args, FeedHandlers::delete);
        deleted.map(|deleted: Value| assert_eq!(deleted, json!({ "deleted": named() })))
    };
    let id = feeds(&home, counts("many")).await.unwrap();
    let is = reads().await;
    for part in ["name", "label", "function", "input", "every_minutes"] {
        assert_eq!(is[part], counts("many")[part]);
    }
    // With what was left out of it said, which is the same shape.
    let number = json!({ "type": "integer", "nullable": false });
    let shape = json!({
        "type": "object", "nullable": false, "fields": { "n": number }, "required": ["n"],
    });
    assert_eq!(is["shape"], shape);
    // At the version it runs, so that no other is chosen unseen.
    assert_eq!(is["entry"], json!("r:local.http:2.0.4"));
    assert_eq!(feeds(&home, is.clone()).await.unwrap(), id);
    assert_eq!(reads().await, is, "the same is no change");
    assert_eq!(feeds(&home, counts("many")).await.unwrap(), id);
    let mut other = counts("many");
    other["every_minutes"] = json!(30);
    assert_eq!(reason(feeds(&home, other).await), "feed_exists");

    let mut pauses = is.clone();
    pauses["paused"] = json!(true);
    assert_eq!(feeds(&home, pauses).await.unwrap(), id);
    let paused = reads().await;
    assert_eq!(paused["paused"], json!(true));
    assert_eq!(home.opus.schedules().next_due().await, Ok(None));
    assert_eq!(reason(feeds(&home, is.clone()).await), "feed_changed");
    assert_eq!(reason(deletes(&is["seen"]).await), "feed_changed");
    let mut goes_on = paused.clone();
    (goes_on["paused"], goes_on["every_minutes"]) = (json!(false), json!(30));
    assert_eq!(feeds(&home, goes_on).await.unwrap(), id);
    assert!(home.opus.schedules().next_due().await.unwrap().is_some());

    let last = reads().await;
    deletes(&last["seen"]).await.unwrap();
    assert_eq!(reason(feeds(&home, last.clone()).await), "feed_not_found");
    let another = feeds(&home, counts("many")).await.unwrap();
    assert_ne!(another, id);
    let made = reads().await;
    for old in [&is, &paused, &last] {
        assert!(made["seen"].as_u64() > old["seen"].as_u64());
        let mut old = old.clone();
        old["label"] = json!("Older");
        assert_eq!(reason(feeds(&home, old.clone()).await), "feed_changed");
        assert_eq!(reason(deletes(&old["seen"]).await), "feed_changed");
    }
    assert_eq!(reads().await, made);
    deletes(&made["seen"]).await.unwrap();

    // One that could not be read back whole is not set.
    let fields =
        |each: Value| -> Value { (0..64).map(|n| (format!("f{n}"), each.clone())).collect() };
    let times = json!({ "type": "object", "fields": fields(json!({ "type": "time" })) });
    let most: Value = (0..8).map(|n| (format!("o{n}"), times.clone())).collect();
    let mut long = counts("many");
    long["shape"] = json!({ "type": "object", "fields": most });
    assert!(long["shape"].to_string().len() < 16_384);
    assert_eq!(reason(feeds(&home, long).await), "feed_invalid");
}

#[tokio::test]
async fn what_would_never_start_is_refused_as_it_is_set() {
    let home = home(&Runtime::nowhere(), FakeCustody::default()).await;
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
        (elsewhere, "schedule_not_found"),
        (
            starting("r:local.gone", "api#fetch", json!({})),
            "entry_not_found",
        ),
        (starting(HTTP, "api#fetches", json!({})), "function_unknown"),
    ] {
        let refused = sets(&home, None, args).await.unwrap_err();
        assert_eq!(refused.refusal().reason.as_str(), reason);
    }
    assert_eq!(schedules_of(&home, json!({})).await.0, []);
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
    let home = home(&Runtime::nowhere(), FakeCustody::default()).await;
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
    let mut worker = Worker::serve();
    let home = home(&worker.runtime, FakeCustody::default()).await;
    resident(&home.sanctum, home.me).await;
    let feed = feeds(&home, counts("many")).await.unwrap();
    let driver = drives(&home).await;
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
    let (listed, _) = feeds_of(&home, json!({})).await;
    let [it] = &listed[..] else {
        panic!("there is one");
    };
    assert_eq!((it.feed, it.state), (feed, FeedState::Active));
    assert_eq!((it.name.as_str(), it.label.as_str()), ("many", "How many"));
    assert_eq!(it.entry, "r:local.http:2.0.4".parse_entry());
    assert_eq!((it.function.as_str(), it.every_minutes), ("api#fetch", 15));
    assert!(it.last.as_ref().is_some_and(|last| last.run.is_some()));
    driver.abort();
}

/// Each kind is listed and ended by its own operations and by no other's, a
/// page at a time, for its own person alone.
#[tokio::test]
async fn each_kind_is_listed_and_ended_by_its_own_operations() {
    let home = home(&Runtime::nowhere(), FakeCustody::default()).await;
    let daily = || note(cron("0 8 * * *", 0));
    let mut made = Vec::new();
    for n in 0..53 {
        home.clock.advance_ms(1);
        if n < 3 {
            creates(&home, None, webhooks::noting()).await.unwrap();
            feeds(&home, counts(&format!("many-{n}"))).await.unwrap();
        }
        made.push(sets(&home, None, daily()).await.unwrap().0);
    }
    let (first, next) = schedules_of(&home, json!({})).await;
    assert_eq!((first.len(), next), (50, Some(made[49])));
    let (rest, end) = schedules_of(&home, json!({ "after": made[49] })).await;
    assert_eq!(end, None);
    let listed: Vec<_> = first.iter().chain(&rest).map(|it| it.schedule).collect();
    assert_eq!(listed, made);
    assert!(first.iter().all(|it| it.state == ScheduleState::Active));
    assert!(first.iter().all(|it| it.last.is_none()));

    let (hooks, _) = webhooks_of(&home, json!({})).await;
    assert_eq!(hooks.len(), 3);
    let (after, _) = webhooks_of(&home, json!({ "after": hooks[0].webhook })).await;
    assert_eq!(after, hooks[1..]);
    assert!(hooks.iter().all(|it| it.state == WebhookState::Active));
    let writes = opus::ops::webhook::Started::Thread(thread());
    assert!(hooks.iter().all(|it| it.starts == writes));
    let (kept, _) = feeds_of(&home, json!({})).await;
    let names: Vec<_> = kept.iter().map(|it| it.name.as_str()).collect();
    assert_eq!(names, ["many-0", "many-1", "many-2"]);
    let (after, _) = feeds_of(&home, json!({ "after": "many-1" })).await;
    assert_eq!(after, kept[2..]);

    // What is of another kind is not there.
    let is_none = |ended: Result<(), GateRejection>, reason: &str| {
        let why = ended.unwrap_err();
        assert_eq!(
            (why.class(), why.refusal().reason.as_str()),
            (Class::NotFound, reason)
        );
    };
    is_none(
        ends_schedule(&home, hooks[0].webhook).await,
        "schedule_not_found",
    );
    is_none(
        ends_schedule(&home, kept[0].feed).await,
        "schedule_not_found",
    );
    is_none(ends_webhook(&home, made[0]).await, "webhook_not_found");
    is_none(ends_webhook(&home, kept[0].feed).await, "webhook_not_found");
    is_none(ends_feed(&home, "many").await, "feed_not_found");
    ends_schedule(&home, made[0]).await.unwrap();
    ends_webhook(&home, hooks[0].webhook).await.unwrap();
    ends_feed(&home, "many-0").await.unwrap();
    assert_eq!(schedules_of(&home, json!({})).await.0[0].schedule, made[1]);
    assert_eq!(webhooks_of(&home, json!({})).await.0, hooks[1..]);
    assert_eq!(feeds_of(&home, json!({})).await.0, kept[1..]);

    // Nobody else has any.
    let other = sanctum::testing::people().seated[1];
    let none = || RawCall::new(to_raw_value(&json!({})).unwrap().into());
    let gate = home.sanctum.gate();
    let theirs = gate.admit::<ScheduleList>(&person(other), none()).await;
    let theirs = ScheduleHandlers::list(&*home.opus, theirs.unwrap()).await;
    let expected = ScheduleListAnswer::Schedules {
        schedules: Vec::new(),
        next: None,
    };
    assert_eq!(theirs, Ok::<_, Refusal>(expected));
}
