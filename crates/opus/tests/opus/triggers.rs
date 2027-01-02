// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What starts by itself, as its person, whoever sends to it and the worker
//! service each see it.

use std::time::Duration;

use arca::{Head, Lane};
use opus::ops::feed::{CameTo, Feed, FeedState};
use opus::ops::schedule::CameTo as LastTime;
use opus::ops::schedule::{Schedule, ScheduleState, Started};
use opus::ops::webhook::{Webhook, WebhookState};
use opus::ops::{
    FeedDelete, FeedHandlers, FeedInspect, FeedList, FeedListAnswer, FeedPause, FeedPauseAnswer,
    FeedResume, FeedResumeAnswer, FeedSet, FeedSetAnswer, FeedValues, RunHandlers, RunStop,
    RunStopAnswer, ScheduleDelete, ScheduleHandlers, ScheduleInspect, ScheduleList,
    ScheduleListAnswer, SchedulePause, SchedulePauseAnswer, ScheduleResume, ScheduleResumeAnswer,
    ScheduleSet, ScheduleSetAnswer, WebhookCreate, WebhookCreateAnswer, WebhookDelete,
    WebhookHandlers, WebhookList, WebhookListAnswer,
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

#[path = "triggers/again.rs"]
mod again;

async fn sets(
    home: &Home,
    key: Option<&str>,
    args: Value,
) -> Result<(StandingId, Option<u64>), GateRejection> {
    sets_by(home, &me(home), key, args).await
}

/// What a change of the schedule or the feed `of` begins from, as `set` takes
/// it: all that is said of it, the revision it is seen at, and whether it is
/// paused.
async fn inspected(home: &Home, of: Value) -> Result<Value, GateRejection> {
    let mut args = answered(home, of).await?;
    let said = args.as_object_mut().unwrap();
    let seen = said.remove("revision").unwrap();
    let is_paused = said["state"] == "paused";
    for how in ["feed", "state", "exact"] {
        said.remove(how);
    }
    said.insert("seen".to_owned(), seen);
    said.insert("seen_paused".to_owned(), json!(is_paused));
    Ok(args)
}

/// The same with all that is said of how it stands.
async fn answered(home: &Home, of: Value) -> Result<Value, GateRejection> {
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
    let whole = whole.as_object().unwrap().clone();
    Ok(whole.into_iter().next().unwrap().1)
}

/// Pauses the schedule or the feed `of`, as its person does who saw it at
/// `seen`, or has just looked at it.
async fn pauses(home: &Home, of: Value, seen: Option<&Value>) -> Result<(), GateRejection> {
    let args = seen_at(home, &of, seen).await;
    if of.get("schedule").is_some() {
        let paused = asks!(
            home,
            &me(home),
            SchedulePause,
            args,
            ScheduleHandlers::pause
        )?;
        assert!(matches!(paused, SchedulePauseAnswer::Paused { .. }));
    } else {
        let paused = asks!(home, &me(home), FeedPause, args, FeedHandlers::pause)?;
        assert!(matches!(paused, FeedPauseAnswer::Paused { .. }));
    }
    Ok(())
}

/// Has it go on, and says when a schedule next starts something.
async fn resumes(
    home: &Home,
    of: Value,
    seen: Option<&Value>,
) -> Result<Option<u64>, GateRejection> {
    let args = seen_at(home, &of, seen).await;
    if of.get("schedule").is_some() {
        let gone = asks!(
            home,
            &me(home),
            ScheduleResume,
            args,
            ScheduleHandlers::resume
        )?;
        let ScheduleResumeAnswer::Resumed { next, .. } = gone else {
            panic!("nobody is asked");
        };
        return Ok(next);
    }
    let gone = asks!(home, &me(home), FeedResume, args, FeedHandlers::resume)?;
    assert!(matches!(gone, FeedResumeAnswer::Resumed { .. }));
    Ok(None)
}

async fn seen_at(home: &Home, of: &Value, seen: Option<&Value>) -> Value {
    let mut args = of.clone();
    args["seen"] = match seen {
        Some(seen) => seen.clone(),
        None => inspected(home, of.clone()).await.unwrap()["seen"].clone(),
    };
    args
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
        let is = is.unwrap_or_else(|_| json!({ "seen": 1, "seen_paused": false }));
        (args["seen"], args["seen_paused"]) = (is["seen"].clone(), is["seen_paused"].clone());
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
        (last.at, last.came_to, schedule.next),
        (due, LastTime::Running, Some(due + 24 * 60 * MINUTE))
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
async fn a_schedule_is_changed_whole_and_is_paused_and_goes_on_by_itself() {
    let home = home(&Runtime::nowhere(), FakeCustody::default()).await;
    let first = note(cron("0 8 * * *", 0));
    let (id, next) = sets(&home, Some("k1"), first.clone()).await.unwrap();
    // The very same call again makes no other.
    assert_eq!(sets(&home, Some("k1"), first).await.unwrap(), (id, next));
    let mut change = fetches(cron("30 9 * * *", 0));
    change["schedule"] = json!(id);
    let (same, _) = sets(&home, None, change.clone()).await.unwrap();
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

    // Paused, it keeps its place and is due nothing, however often it is, and
    // set to what it is already, it stays so.
    let it = || json!({ "schedule": id });
    for _ in 0..2 {
        pauses(&home, it(), None).await.unwrap();
        let paused = ("Fetch".to_owned(), ScheduleState::Paused, None);
        assert_eq!(shown().await, paused);
        assert_eq!(sets(&home, None, change.clone()).await.unwrap(), (id, None));
    }
    assert_eq!(home.opus.schedules().next_due().await, Ok(None));
    for _ in 0..2 {
        assert_eq!(resumes(&home, it(), None).await.unwrap(), next);
    }
    // One that was paused elsewhere goes on the same way.
    suspends(&home, id, false).await;
    assert_eq!(shown().await.1, ScheduleState::Paused);
    assert_eq!(resumes(&home, it(), None).await.unwrap(), next);
    assert_eq!(shown().await, ("Fetch".to_owned(), state, next));
}

fn reason<T: std::fmt::Debug>(refused: Result<T, GateRejection>) -> String {
    refused.unwrap_err().refusal().reason.as_str().to_owned()
}

/// What its person reads of a schedule is all there is to set of it, and goes
/// back as it was read: one part is changed and nothing else is, and it stays
/// paused or goes on as it did. A form that was opened before any change since
/// changes nothing.
#[tokio::test]
async fn a_schedule_is_changed_from_what_it_is_and_by_no_form_that_is_older() {
    let home = home(&Runtime::nowhere(), FakeCustody::default()).await;
    for first in [note(cron("0 8 * * *", 480)), fetches(cron("0 8 * * *", 0))] {
        let (id, next) = sets(&home, None, first.clone()).await.unwrap();
        let it = || json!({ "schedule": id });
        let reads = async || inspected(&home, it()).await.unwrap();
        let state = async || answered(&home, it()).await.unwrap()["state"].clone();
        let is = reads().await;
        for part in ["title", "when", "starts"] {
            assert_eq!(is[part], first[part]);
        }
        assert_eq!(state().await, "active");
        assert_eq!(sets(&home, None, is.clone()).await.unwrap(), (id, next));
        assert_eq!(reads().await, is, "the same is no change");

        // It is the same schedule while it is paused, called something else
        // or not, and stays so.
        pauses(&home, it(), Some(&is["seen"])).await.unwrap();
        let mut titled = reads().await;
        assert_eq!(titled["seen"], is["seen"]);
        titled["title"] = json!("Evenings");
        assert_eq!(sets(&home, None, titled).await.unwrap(), (id, None));
        assert_eq!(state().await, "paused");
        let now = reads().await;
        assert!(now["seen"].as_u64() > is["seen"].as_u64());
        assert_eq!(
            (&now["title"], &now["starts"]),
            (&json!("Evenings"), &first["starts"])
        );

        // The first form would have it called as it was.
        let old = is.clone();
        let changed = "schedule_changed";
        assert_eq!(reason(sets(&home, None, old.clone()).await), changed);
        assert_eq!(
            reason(resumes(&home, it(), Some(&is["seen"])).await),
            changed
        );
        assert_eq!(reads().await, now);
        assert_eq!(
            resumes(&home, it(), Some(&now["seen"])).await.unwrap(),
            next
        );
        assert_eq!(
            reason(pauses(&home, it(), Some(&is["seen"])).await),
            changed
        );
        assert_eq!(state().await, "active");

        ends_schedule(&home, id).await.unwrap();
        assert_eq!(reason(sets(&home, None, old).await), "schedule_not_found");
        assert_eq!(schedules_of(&home, json!({})).await.0, []);
    }
    let (id, _) = sets(&home, None, note(cron("0 8 * * *", 0))).await.unwrap();
    for half in [
        json!({ "seen": 1 }),
        json!({ "schedule": id }),
        json!({ "schedule": id, "seen": 1 }),
        json!({ "seen_paused": true }),
    ] {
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

    // Paused, it is changed and stays so, and goes on once it is resumed.
    let state = async || answered(&home, named()).await.unwrap()["state"].clone();
    pauses(&home, named(), Some(&is["seen"])).await.unwrap();
    let mut often = reads().await;
    assert_eq!(often["seen"], is["seen"]);
    often["every_minutes"] = json!(30);
    assert_eq!(feeds(&home, often).await.unwrap(), id);
    assert_eq!(home.opus.schedules().next_due().await, Ok(None));
    assert_eq!(state().await, "paused");
    let paused = reads().await;
    let changed = "feed_changed";
    assert_eq!(reason(feeds(&home, is.clone()).await), changed);
    assert_eq!(reason(deletes(&is["seen"]).await), changed);
    assert_eq!(
        reason(resumes(&home, named(), Some(&is["seen"])).await),
        changed
    );
    resumes(&home, named(), Some(&paused["seen"]))
        .await
        .unwrap();
    assert_eq!(
        reason(pauses(&home, named(), Some(&is["seen"])).await),
        changed
    );
    assert!(home.opus.schedules().next_due().await.unwrap().is_some());
    let last = reads().await;
    assert_eq!(
        (state().await, &last["seen"]),
        (json!("active"), &paused["seen"])
    );
    for seen in ["seen", "seen_paused"] {
        let mut half = last.clone();
        half["label"] = json!("Half");
        half.as_object_mut().unwrap().remove(seen);
        assert_eq!(reason(feeds(&home, half).await), "feed_unseen");
    }

    deletes(&last["seen"]).await.unwrap();
    assert_eq!(reason(feeds(&home, last.clone()).await), "feed_not_found");
    let another = feeds(&home, counts("many")).await.unwrap();
    assert_ne!(another, id);
    let made = reads().await;
    for old in [&is, &paused] {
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

/// What a form said of the state, that it is paused or that it goes on, is so
/// still as it is sent, or nothing is changed: its person was told what comes of
/// it by that. It is so whoever turned it meanwhile, elsewhere or as they sign
/// for it after a restore, and whether or not anybody heard of it yet.
#[tokio::test]
async fn a_form_changes_nothing_that_was_paused_or_resumed_since() {
    let home = home(&Runtime::nowhere(), FakeCustody::default()).await;
    let (schedule, _) = sets(&home, None, fetches(cron("0 8 * * *", 0)))
        .await
        .unwrap();
    let feed = feeds(&home, counts("many")).await.unwrap();
    let other = json!({ "url": "https://other.example/" });
    let sends = async |form: &Value| match form.get("schedule") {
        Some(_) => sets(&home, None, form.clone()).await.map(drop),
        None => feeds(&home, form.clone()).await.map(drop),
    };
    for (id, of, changed) in [
        (
            schedule,
            json!({ "schedule": schedule }),
            "schedule_changed",
        ),
        (feed, json!({ "name": "many" }), "feed_changed"),
    ] {
        for goes_on in [true, false] {
            suspends(&home, id, !goes_on).await;
            let mut form = inspected(&home, of.clone()).await.unwrap();
            if form.get("starts").is_some() {
                form["starts"]["reagent"]["input"] = other.clone();
            } else {
                form["input"] = other.clone();
            }
            suspends(&home, id, goes_on).await;
            let is = answered(&home, of.clone()).await.unwrap();
            assert_eq!(reason(sends(&form).await), changed, "{goes_on}");
            assert_eq!(answered(&home, of.clone()).await.unwrap(), is);
            assert_eq!(is["state"], if goes_on { "active" } else { "paused" });
        }
        // As it is by now, it is changed from there, and stays as it is.
        let mut form = inspected(&home, of.clone()).await.unwrap();
        form[if id == feed { "label" } else { "title" }] = json!("Another");
        sends(&form).await.unwrap();
        let is = answered(&home, of).await.unwrap();
        assert_eq!(is["state"], "paused");
    }
}

/// A single time that passed while its schedule was paused leaves it paused,
/// and its person changes it without having it go on: only they say that. One
/// that came to its end by itself goes on as it is given another time.
#[tokio::test]
async fn a_single_time_that_passed_in_a_pause_leaves_it_paused() {
    let home = home(&Runtime::nowhere(), FakeCustody::default()).await;
    let start = home.clock.now().0;
    let (paused, _) = sets(&home, None, note(at(start + MINUTE))).await.unwrap();
    pauses(&home, json!({ "schedule": paused }), None)
        .await
        .unwrap();
    let (over, _) = sets(&home, None, note(at(start + MINUTE))).await.unwrap();
    home.clock.advance_ms(2 * MINUTE);
    let driver = drives(&home).await;
    let state = async |id: StandingId| {
        let is = answered(&home, json!({ "schedule": id })).await.unwrap();
        is["state"].clone()
    };
    assert_eq!(
        (state(paused).await, state(over).await),
        (json!("paused"), json!("over"))
    );
    let next = start + 60 * MINUTE;
    for (id, title, next) in [(paused, "Later", None), (over, "Again", Some(next))] {
        let mut change = inspected(&home, json!({ "schedule": id })).await.unwrap();
        change["title"] = json!(title);
        let titled = sets(&home, None, change).await.unwrap();
        assert_eq!(titled, (id, None));
        let mut change = inspected(&home, json!({ "schedule": id })).await.unwrap();
        change["when"] = at(start + 60 * MINUTE);
        assert_eq!(sets(&home, None, change).await.unwrap(), (id, next));
    }
    assert_eq!(
        (state(paused).await, state(over).await),
        (json!("paused"), json!("active"))
    );
    let resumed = resumes(&home, json!({ "schedule": paused }), None).await;
    assert_eq!(resumed.unwrap(), Some(next));
    driver.abort();
}

/// Whoever keeps numbers as doubles is told where they would send another one
/// back, and what is only paused is given what it was to the digit.
#[tokio::test]
async fn what_a_browser_cannot_keep_is_said_and_a_pause_leaves_it_as_it_is() {
    let home = home(&Runtime::nowhere(), FakeCustody::default()).await;
    let raw = |text: &str| serde_json::value::RawValue::from_string(text.to_owned()).unwrap();
    for (number, exact) in [
        ("9007199254740993", false),
        ("-9007199254740992", false),
        ("1.0", false),
        ("9007199254740991", true),
        ("-0.5", true),
        ("0.25", true),
    ] {
        let input = format!(r#"{{"deep":[{{"n":{number}}}]}}"#);
        let schedule = format!(
            r#"{{"title":"Bill","when":{{"cron":{{"expression":"0 8 * * *","zone":0}}}},"starts":{{"reagent":{{"entry":"{HTTP}","function":"api#fetch","input":{input}}}}}}}"#
        );
        let set = asks!(
            home,
            &me(&home),
            ScheduleSet,
            None,
            raw(&schedule),
            ScheduleHandlers::set,
            ScheduleHandlers::set_repeat
        );
        let ScheduleSetAnswer::Set { schedule: id, .. } = set.unwrap() else {
            panic!("nobody is asked");
        };
        let name = "bill";
        let feed = format!(
            r#"{{"name":"{name}","label":"Bill","entry":"{HTTP}","function":"api#fetch","input":{input},"shape":{{"type":"string"}},"every_minutes":5}}"#
        );
        let set = asks!(home, &me(&home), FeedSet, raw(&feed), FeedHandlers::set);
        assert!(matches!(set.unwrap(), FeedSetAnswer::Set { .. }));
        for of in [json!({ "schedule": id }), json!({ "name": name })] {
            let read = async || -> Box<serde_json::value::RawValue> {
                match of.get("schedule") {
                    Some(_) => asks!(
                        home,
                        &me(&home),
                        ScheduleInspect,
                        of,
                        ScheduleHandlers::inspect
                    ),
                    None => asks!(home, &me(&home), FeedInspect, of, FeedHandlers::inspect),
                }
                .unwrap()
            };
            let is = answered(&home, of.clone()).await.unwrap();
            assert_eq!(is["exact"], json!(exact), "{number}");
            assert!(read().await.get().contains(&input), "{number}");
            pauses(&home, of.clone(), Some(&is["revision"]))
                .await
                .unwrap();
            assert!(read().await.get().contains(&input), "{number}");
        }
        ends_schedule(&home, id).await.unwrap();
        ends_feed(&home, name).await.unwrap();
    }
}

/// What starts by itself is paused though the disk is nearly full, and by whom
/// has asked for as much as they may: it only takes away. Nothing of it starts
/// from then on. To have it go on, or to change it, waits for room.
#[tokio::test]
async fn a_pause_waits_for_no_room() {
    for is_full in [true, false] {
        let home = home(&Runtime::nowhere(), FakeCustody::default()).await;
        let (schedule, _) = sets(&home, None, fetches(cron("* * * * *", 0)))
            .await
            .unwrap();
        feeds(&home, counts("many")).await.unwrap();
        let both = [json!({ "schedule": schedule }), json!({ "name": "many" })];
        let mut seen = Vec::new();
        for of in &both {
            seen.push(inspected(&home, of.clone()).await.unwrap()["seen"].clone());
        }
        let store = home.sanctum.store();
        let room = |free: u64| {
            home.clock.leave_free(free);
            arca::testkit::look_at_disk(store);
        };
        let why = if is_full {
            room(0);
            "storage_depleted"
        } else {
            home.rights.too_often(home.me);
            "rate_limited"
        };
        let mut other = counts("many");
        (other["seen"], other["label"]) = (seen[1].clone(), json!("Another"));
        other["seen_paused"] = json!(false);
        assert_eq!(reason(feeds(&home, other).await), why);
        for (of, seen) in both.iter().zip(&seen) {
            pauses(&home, of.clone(), Some(seen)).await.unwrap();
            assert_eq!(reason(resumes(&home, of.clone(), Some(seen)).await), why);
        }
        home.clock.advance_ms(10 * MINUTE);
        room(u64::MAX);
        assert_eq!(home.opus.schedules().next_due().await, Ok(None), "{why}");
        if is_full {
            for (of, seen) in both.iter().zip(&seen) {
                resumes(&home, of.clone(), Some(seen)).await.unwrap();
            }
            assert!(home.opus.schedules().next_due().await.unwrap().is_some());
        }
    }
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
            "“Name” can have lowercase letters, digits and hyphens, such as page-title: at most 48, and not starting with a hyphen",
        ),
        (
            with("every_minutes", json!(7)),
            "“Every (minutes)”: it isn't one of the allowed values",
        ),
        (
            with("entry", json!("t:local.weather-lookup")),
            "“Reagent”: it isn't a reagent, or it has a version",
        ),
        (
            with(
                "shape",
                json!({ "type": "object", "fields": { "n": { "type": "count" } } }),
            ),
            "“Expected result”, at fields/n/type: there is no such type",
        ),
        (
            with("shape", json!({ "type": "list" })),
            "“Expected result”, at of: it is missing",
        ),
    ] {
        let refused = feeds(&home, args).await.unwrap_err();
        assert_eq!(refused.class(), Class::InvalidArgument);
        let expected = format!("The feed wasn't set up. {said}.");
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

/// Whoever looks at a schedule is told what its last time came to, as of a feed:
/// that a note was said, that its run was stopped, and that nothing could begin.
#[tokio::test]
async fn a_schedule_says_what_its_last_time_came_to() {
    let mut worker = Worker::serve();
    let home = home(&worker.runtime, FakeCustody::default()).await;
    resident(&home.sanctum, home.me).await;
    let looks = async || {
        let (listed, _) = schedules_of(&home, json!({})).await;
        let [it] = &listed[..] else {
            panic!("there is one");
        };
        it.last.clone().map(|last| (last.came_to, last.run))
    };
    let comes = async |id: StandingId| {
        let (listed, _) = schedules_of(&home, json!({})).await;
        let due = listed.iter().find(|it| it.schedule == id).unwrap().next;
        home.clock.advance_ms(due.unwrap() - home.clock.now().0);
    };
    let driver = drives(&home).await;

    let (said, _) = sets(&home, None, note(cron("* * * * *", 0))).await.unwrap();
    assert_eq!(looks().await, None);
    comes(said).await;
    home.tasks.settle().await;
    while looks().await.is_none() {
        home.tasks.settle().await;
        tokio::task::yield_now().await;
    }
    assert_eq!(looks().await, Some((LastTime::Done, None)));
    // What it starts from now on says nothing of that time.
    let mut another = fetches(cron("* * * * *", 0));
    another["schedule"] = json!(said);
    sets(&home, None, another).await.unwrap();
    assert_eq!(looks().await, Some((LastTime::Done, None)));
    ends_schedule(&home, said).await.unwrap();

    let (runs, _) = sets(&home, None, fetches(cron("* * * * *", 0)))
        .await
        .unwrap();
    comes(runs).await;
    loop {
        home.tasks.settle().await;
        tokio::select! {
            biased;
            _ = worker.started.recv() => break,
            () = tokio::task::yield_now() => {}
        }
    }
    let (goes, run) = looks().await.unwrap();
    assert_eq!(goes, LastTime::Running);
    let args = json!({ "run": run.unwrap() });
    let stopped: Result<RunStopAnswer, GateRejection> =
        asks!(&home, &me(&home), RunStop, args, RunHandlers::stop);
    stopped.unwrap();
    assert_eq!(looks().await, Some((LastTime::Stopped, run)));
    driver.abort();
}

/// Whoever looks at a feed is told what came of its last run, and since when
/// there is nothing newer: one that keeps nothing any more is told by it.
#[tokio::test]
async fn a_feed_says_what_its_last_run_came_to_and_when_it_last_kept_a_result() {
    let mut worker = Worker::serve();
    let home = home(&worker.runtime, FakeCustody::default()).await;
    resident(&home.sanctum, home.me).await;
    feeds(&home, counts("many")).await.unwrap();
    let driver = drives(&home).await;
    let looks = async || {
        let (listed, _) = feeds_of(&home, json!({})).await;
        let [it] = &listed[..] else {
            panic!("there is one");
        };
        let last = it.last.clone().unwrap();
        (last.came_to, last.run.unwrap(), it.kept_at)
    };
    let mut kept_at = None;
    for (output, came_to) in [
        (Some(r#"{"n":7}"#), CameTo::Kept),
        // It is no whole number, which the feed was set to hold to.
        (Some(r#"{"n":"seven"}"#), CameTo::Unfit),
        (None, CameTo::Stopped),
    ] {
        let started = loop {
            home.tasks.settle().await;
            tokio::select! {
                biased;
                started = worker.started.recv() => break started.unwrap(),
                () = tokio::task::yield_now() => {}
            }
        };
        let (goes, run, kept) = looks().await;
        assert_eq!((goes, kept), (CameTo::Running, kept_at));
        if let Some(output) = output {
            let mut runner = Runner::of(&home.opus, &started, "run_one");
            assert_eq!(runner.attach(&started).await, Reply::Ok(value("{}")));
            let outcome = format!(
                r#"{{"outcome":{{"attempt":"{}","execution_id":"{}","fence":1,"output":{output},
                "status":"completed","uncertain":[]}}}}"#,
                runner.attempt.attempt, runner.attempt.execution_id
            );
            let closed = runner.call(Callback::Complete, &outcome).await;
            assert_eq!(closed.ok(), value(output));
        } else {
            let args = json!({ "run": run });
            let stopped: Result<RunStopAnswer, GateRejection> =
                asks!(&home, &me(&home), RunStop, args, RunHandlers::stop);
            assert_eq!(stopped.unwrap(), RunStopAnswer::Stopped { run });
        }
        if came_to == CameTo::Kept {
            kept_at = Some(home.clock.now().0);
        }
        assert_eq!(looks().await, (came_to, run, kept_at));
        home.clock.advance_ms(15 * MINUTE);
    }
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

#[tokio::test]
async fn what_the_last_run_of_a_feed_returned_is_kept_whatever_the_clock_says() {
    let mut worker = Worker::serve();
    let home = home(&worker.runtime, FakeCustody::default()).await;
    resident(&home.sanctum, home.me).await;
    feeds(&home, counts("many")).await.unwrap();
    let driver = drives(&home).await;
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
    home.clock.set_back_ms(100);
    let output = r#"{"n":7}"#;
    let outcome = format!(
        r#"{{"outcome":{{"attempt":"{}","execution_id":"{}","fence":1,"output":{output},
        "status":"completed","uncertain":[]}}}}"#,
        runner.attempt.attempt, runner.attempt.execution_id
    );
    assert_eq!(
        runner.call(Callback::Complete, &outcome).await.ok(),
        value(output)
    );
    driver.abort();
    let feed = feeds_of(&home, json!({})).await.0.pop().unwrap();
    assert_eq!(feed.kept_at, Some(home.clock.now().0));
    assert_eq!(feed.last.unwrap().came_to, CameTo::Kept);
}

#[tokio::test]
async fn a_feed_that_is_changed_runs_at_once_though_it_ran_at_that_very_moment() {
    let home = home(&Runtime::nowhere(), FakeCustody::default()).await;
    feeds(&home, counts("many")).await.unwrap();
    let driver = drives(&home).await;
    let read = async || feeds_of(&home, json!({})).await.0.pop().unwrap();
    let advanced = async || {
        tokio::time::timeout(Duration::from_secs(5), async {
            while read().await.next == Some(home.clock.now().0) {
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap()
    };
    advanced().await;
    let old = read().await.last.unwrap();
    let mut args = inspected(&home, json!({"name":"many"})).await.unwrap();
    args["every_minutes"] = json!(30);
    feeds(&home, args).await.unwrap();
    assert_eq!(read().await.next, Some(home.clock.now().0 + 1));
    home.clock.advance_ms(1);
    advanced().await;
    driver.abort();
    assert_eq!(read().await.last.unwrap().at, old.at + 1);
}

#[tokio::test]
async fn a_schedule_whose_start_is_due_is_active_until_it_fired() {
    let home = home(&Runtime::nowhere(), FakeCustody::default()).await;
    let due = home.clock.now().0 + MINUTE;
    let (id, _) = sets(&home, None, note(at(due))).await.unwrap();
    suspends(&home, id, false).await;
    suspends(&home, id, true).await;
    home.clock.advance_ms(MINUTE + 1);
    let before = answered(&home, json!({"schedule":id})).await.unwrap();
    let listed = schedules_of(&home, json!({})).await.0.pop().unwrap();
    // A repeated Resume on this already active schedule catches up with
    // the change before returning the pending time.
    let next = resumes(&home, json!({"schedule":id}), None).await.unwrap();
    assert_eq!(next, Some(due));
    let mut fired = home.sanctum.store().signal(Head::of(SCHEDULE_FIRED));
    fired.mark_unchanged();
    let driver = drives(&home).await;
    fires(&mut fired).await;
    driver.abort();
    assert_eq!(before["state"], "active");
    assert_eq!(listed.state, ScheduleState::Active);
}

#[tokio::test]
async fn every_saved_trigger_has_a_place_a_finished_one_too() {
    let home = home(&Runtime::nowhere(), FakeCustody::default()).await;
    let due = home.clock.now().0 + MINUTE;
    let (id, _) = sets(&home, None, note(at(due))).await.unwrap();
    home.clock.advance_ms(MINUTE + 1);
    let driver = drives(&home).await;
    let shown = answered(&home, json!({"schedule":id})).await.unwrap();
    assert_eq!(shown["state"], "over");
    driver.abort();
    for _ in 0..127 {
        creates(&home, None, webhooks::noting()).await.unwrap();
    }
    let refused = feeds(&home, counts("many")).await.unwrap_err();
    let refused = refused.refusal();
    assert_eq!(refused.reason.as_str(), "trigger_limit");
    assert!(
        refused
            .message
            .contains("Finished and paused ones count too.")
    );
    ends_schedule(&home, id).await.unwrap();
    feeds(&home, counts("many")).await.unwrap();
}

#[tokio::test]
async fn a_single_time_is_fired_once_whatever_two_screens_change_around_it() {
    // The second screen may change the title while paused, just before
    // the first screen tries to resume. Test all sides of the due instant.
    for offset in [MINUTE - 1, MINUTE, MINUTE + 1] {
        let home = home(&Runtime::nowhere(), FakeCustody::default()).await;
        let due = home.clock.now().0 + MINUTE;
        let (id, _) = sets(&home, None, note(at(due))).await.unwrap();
        let of = || json!({"schedule":id});
        let read = async || inspected(&home, of()).await.unwrap();
        let mut a = read().await;
        pauses(&home, of(), None).await.unwrap();
        a["title"] = json!("Old change");
        assert_eq!(reason(sets(&home, None, a).await), "schedule_changed");
        let mut b = read().await;
        let old = b["seen"].clone();
        b["title"] = json!("Revised");
        assert_eq!(sets(&home, None, b).await.unwrap(), (id, None));
        assert_eq!(
            reason(resumes(&home, of(), Some(&old)).await),
            "schedule_changed"
        );
        home.clock.advance_ms(offset);
        let answer = resumes(&home, of(), None).await;
        if offset < MINUTE {
            assert_eq!(answer.unwrap(), Some(due));
            home.clock.advance_ms(2);
            let mut change = read().await;
            change["title"] = json!("Revised while due");
            assert_eq!(sets(&home, None, change).await.unwrap(), (id, Some(due)));
            let mut fired = home.sanctum.store().signal(Head::of(SCHEDULE_FIRED));
            fired.mark_unchanged();
            let driver = drives(&home).await;
            fires(&mut fired).await;
            assert_eq!(answered(&home, of()).await.unwrap()["state"], "over");
            assert_eq!(home.opus.schedules().next_due().await.unwrap(), None);
            driver.abort();
        } else {
            assert_eq!(reason(answer), "schedule_over");
            assert_eq!(answered(&home, of()).await.unwrap()["state"], "paused");
            assert_eq!(home.opus.schedules().next_due().await.unwrap(), None);
        }
    }
}

#[tokio::test]
async fn a_feed_that_two_screens_change_and_resume_at_a_moment_it_ran_at_runs_at_the_next() {
    let home = home(&Runtime::nowhere(), FakeCustody::default()).await;
    let now = home.clock.now().0;
    feeds(&home, counts("many")).await.unwrap();
    let driver = drives(&home).await;
    let of = || json!({"name":"many"});
    let read = async || feeds_of(&home, json!({})).await.0.pop().unwrap();
    let poll = async |expected: u64| {
        tokio::time::timeout(Duration::from_secs(10), async {
            while read().await.last.map(|it| it.at) != Some(expected) {
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap()
    };
    poll(now).await;
    let mut a = inspected(&home, of()).await.unwrap();
    pauses(&home, of(), None).await.unwrap();
    a["label"] = json!("Older");
    assert_eq!(reason(feeds(&home, a).await), "feed_changed");
    let mut b = inspected(&home, of()).await.unwrap();
    let old = b["seen"].clone();
    b["label"] = json!("Newer");
    feeds(&home, b).await.unwrap();
    assert_eq!(
        reason(resumes(&home, of(), Some(&old)).await),
        "feed_changed"
    );
    assert!(read().await.next.is_none());
    for _ in 0..2 {
        resumes(&home, of(), None).await.unwrap();
        assert_eq!(read().await.next, Some(now + 1));
        assert!(read().await.last.is_none());
    }
    pauses(&home, of(), None).await.unwrap();
    home.clock.advance_ms(1);
    assert!(read().await.last.is_none());
    resumes(&home, of(), None).await.unwrap();
    poll(now + 1).await;
    driver.abort();
}

#[tokio::test]
async fn a_feed_that_is_resumed_before_its_pause_was_heard_of_runs_at_once() {
    let mut worker = Worker::serve();
    let home = home(&worker.runtime, FakeCustody::default()).await;
    resident(&home.sanctum, home.me).await;
    feeds(&home, counts("many")).await.unwrap();
    let driver = drives(&home).await;
    let read = async || feeds_of(&home, json!({})).await.0.pop().unwrap();
    let wait = Duration::from_secs(15);
    let started = tokio::time::timeout(wait, async {
        loop {
            home.tasks.settle().await;
            tokio::select! {
                biased;
                started = worker.started.recv() => break started.unwrap(),
                () = tokio::task::yield_now() => {}
            }
        }
    })
    .await
    .unwrap();
    let mut runner = Runner::of(&home.opus, &started, "run_one");
    assert_eq!(runner.attach(&started).await, Reply::Ok(value("{}")));
    let old = read().await.last.unwrap().run.unwrap();
    let of = || json!({"name":"many"});
    let a = inspected(&home, of()).await.unwrap();
    pauses(&home, of(), Some(&a["seen"])).await.unwrap();
    let b = inspected(&home, of()).await.unwrap();
    assert_eq!(b["seen_paused"], true);
    home.clock.advance_ms(100);
    let now = home.clock.now().0;
    // Process the immediate start first. The pause record is delivered later.
    resumes(&home, of(), Some(&b["seen"])).await.unwrap();
    tokio::time::timeout(wait, async {
        while read().await.next == Some(now) {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    let (_cancel, pending) = home.tasks.take("opus.standing").unwrap();
    let pending = tokio::spawn(pending);
    tokio::time::timeout(wait, async {
        while home.run(old).await.unwrap().state != RunState::Ended(RunEnd::Stopped) {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    let feed = read().await;
    let last = feed.last.unwrap();
    driver.abort();
    pending.abort();
    assert!(
        last.run != Some(old) || feed.next.is_some_and(|due| due <= now + 1),
        "resumed at {now}, still showing {:?} at {}, next {:?}",
        last.came_to,
        last.at,
        feed.next
    );
}
