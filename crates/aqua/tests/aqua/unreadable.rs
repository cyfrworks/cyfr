// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A row that does not read is no row that is gone: what comes for it is owed
//! until it reads again.

use std::collections::BTreeSet;

use aqua::ops::thread::ThreadEvent;
use aqua::ops::{
    CrewHandlers, CrewInspect, CrewInspectAnswer, CrewSet, CrewSetAnswer, ThreadCreate,
    ThreadCreateAnswer, ThreadHandlers,
};
use aqua::testkit::delivers;
use arca::testkit::by_hand;
use arca::{Delivery, Lane, LeaseKeeper};
use opus::RunState;
use opus::testkit::Scripted;
use prima::task::Exit;
use prima::{Actor, Catalog, EntryRef, RunId, ThreadId, ThreadRef};
use sanctum::testing::{self, Parts, athanor_of, person};
use serde_json::json;

use super::assistant::{admitted, fires, hears, owes, schedule, workspace};
use super::pressed::{acts, controls, draws};
use super::seed::{Place, Release};
use super::turns::{Home, ended, home, in_a_word, me, says, turn, until_it_waits};

fn opens(place: &Place) -> (Home, LeaseKeeper) {
    let parts = Parts {
        catalog: canvas::ops::declare(Catalog::default()),
        ..Parts::default()
    };
    place.opens_of(parts, aqua::DOMAIN, &Release::of("v1"))
}

async fn closes(home: Home, lease: LeaseKeeper) {
    drop(home);
    lease.release().await.unwrap();
}

/// What comes for a thread of a person's while they are at something else.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Comes {
    Fires,
    Pressed,
    Built,
}

/// Has it come for `thread`, and is owed to whoever hears of it.
async fn comes(home: &Home, thread: ThreadId, what: Comes) {
    match what {
        Comes::Fires => {
            let schedule = schedule(home, thread, "Good morning").await;
            let fired = json!(opus::ScheduleFired {
                schedule,
                due_at: 1,
                thread,
            });
            owes(home, opus::SCHEDULE_FIRED, format!("{schedule}:1"), fired).await;
        }
        Comes::Pressed => {
            let on = ThreadRef::Own(thread);
            draws(home, on, 0, controls()).await;
            assert!(acts(home, "a1", (on, "go"), json!({ "pressed": {} })).await);
        }
        Comes::Built => {
            let says = json!({ "body": "Build it", "thread": thread });
            let caller = person(me());
            home.send(&caller, "k1", says).await.unwrap();
            let id = turn(home, thread).await;
            let built = json!(compendium::BuildEnded {
                build: RunId::mint(1, [3; 10]),
                entry: EntryRef::parse("t:local.clock:1.0.0").unwrap(),
                by: Actor::Turn { id, person: me() },
                built: true,
            });
            owes(home, compendium::BUILD_ENDED, "build-1".to_owned(), built).await;
        }
    }
}

/// What makes one of the crew not read, and what makes them read again.
const DOES_NOT_READ: [[&str; 2]; 2] = [
    ["brain = '{}'", "brain = NULL"],
    // The revision they are at is not there.
    ["revision = revision + 100", "revision = revision - 100"],
];

/// Nobody answers for one of the crew who is there and does not read: what
/// their person says in that one's thread is refused, and kept with them. In
/// the thread of one who is retired their Aqua answers, and says that it does.
#[tokio::test]
async fn one_of_the_crew_who_does_not_read_is_answered_for_by_nobody() {
    for [breaks, mends] in DOES_NOT_READ {
        nobody_answers_for_one_who(breaks, mends).await;
    }
}

async fn nobody_answers_for_one_who(breaks: &str, mends: &str) {
    let place = Place::new();
    let (home, lease) = opens(&place);
    testing::resident(&home.sanctum, me()).await;
    sets(&home, json!({ "name": "ada", "text": "You are Ada." })).await;
    let caller = person(me());
    let with = json!({ "title": "Sums", "member": "ada" });
    let thread = admitted::<ThreadCreate>(&home, me(), "t1", &with).await;
    let thread = ThreadHandlers::create(&*home.aqua, thread).await;
    let ThreadCreateAnswer::Created { thread } = thread.unwrap();
    closes(home, lease).await;

    let is_now = |how: &str| {
        let sql = format!("UPDATE aqua_crew_revisions SET {how} WHERE name = 'ada'");
        by_hand(&place.0, &sql);
    };
    is_now(breaks);
    let (home, lease) = opens(&place);
    let says = json!({ "body": "2+2?", "thread": thread });
    let refused = home.send(&caller, "k1", says.clone()).await.unwrap_err();
    assert_eq!(refused.refusal().reason.as_str(), "crew_unreadable");
    assert!(home.begun().is_none());
    closes(home, lease).await;

    is_now(mends);
    let (home, _lease) = opens(&place);
    home.send(&caller, "k2", says).await.unwrap();
    assert_eq!(answers(&home, thread, 1).await.as_deref(), Some("ada"));
    home.stop(me(), thread).await.unwrap();
    sets(
        &home,
        json!({ "name": "ada", "text": "You are Ada.", "retired": true }),
    )
    .await;
    let more = json!({ "body": "And 3+3?", "thread": thread });
    home.send(&caller, "k3", more).await.unwrap();
    assert_eq!(answers(&home, thread, 2).await, None);
}

/// Ada answers, and is asked more behind that. By then she does not read. Her
/// answer stands, what was asked behind it is kept and her person is told, and
/// it is answered once, when she reads again.
#[tokio::test]
async fn one_who_does_not_read_undoes_no_answer_from_before() {
    let script = Scripted::default()
        .then(Ok(RunState::Running))
        .then(ended(&says("Six.")));
    let home = home(script);
    testing::resident(&home.sanctum, me()).await;
    let thread = with_ada(&home).await;
    let asks = async |key: &str, body: &str| {
        let says = json!({ "body": body, "thread": thread });
        home.send(&person(me()), key, says).await.unwrap();
    };
    asks("k1", "2+2?").await;
    let mut carried = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut carried).await, None);
    asks("k2", "3+3?").await;
    is_at(&home, "ada", 100).await;
    home.answers(0, &says("Four.")).await;
    assert_eq!(carried.await, Exit::Done);
    hears(&home, "aqua.next").await;
    assert!(home.begun().is_none());
    let read = async || {
        let read = home.read(me(), thread).await.into_iter();
        read.map(|(_, said)| said).collect::<Vec<_>>()
    };
    let by_then = read().await;
    let told = |said: &&String| said.contains("could not be read");
    assert_eq!(by_then.iter().filter(told).count(), 1, "{by_then:?}");
    let but_that: Vec<_> = by_then.iter().filter(|it| !told(it)).collect();
    let expected = ["person: 2+2?", "person: 3+3?", "aqua: Four.", "Answered"];
    assert_eq!(but_that, expected);

    is_at(&home, "ada", 1).await;
    sets(&home, json!({ "name": "bob", "text": "You are Bob." })).await;
    home.carry().await;
    let after = read().await;
    assert_eq!(after[by_then.len()..], ["aqua: Six.", "Answered"]);
    assert_eq!(home.runs.started().len(), 2);
}

/// What waits in Ada's thread and in another begins as their person's account
/// is read again. That she does not read keeps the other from nothing.
#[tokio::test]
async fn one_who_does_not_read_keeps_no_other_thread_from_beginning() {
    let script = Scripted::default()
        .then(ended(&says("Hello.")))
        .then(ended(&says("Watered.")));
    let home = home(script);
    testing::resident(&home.sanctum, me()).await;
    let (hers, other) = (with_ada(&home).await, workspace(&home).await);
    let says_hi = json!({ "body": "Hi", "thread": hers });
    home.send(&person(me()), "k1", says_hi).await.unwrap();
    home.carry().await;
    testing::pauses(&home.sanctum, me()).await;
    let schedule = schedule(&home, other, "Water the plants").await;
    for (nth, thread) in [(1, hers), (2, other)] {
        fires(&home, schedule, thread, nth).await;
    }
    assert!(home.begun().is_none());
    is_at(&home, "ada", 100).await;

    testing::resumes(&home.sanctum, me()).await;
    hears(&home, "aqua.next").await;
    home.carry().await;
    let last = async |thread: ThreadId| home.read(me(), thread).await.pop().unwrap().1;
    assert_eq!(last(other).await, "Answered");
    assert!(last(hers).await.contains("could not be read"));
    assert_eq!(home.runs.started().len(), 2);
}

/// A thread is listed with whether the one it is with answers there now.
#[tokio::test]
async fn a_thread_says_whether_the_one_it_is_with_answers_there() {
    use aqua::ops::{ThreadList, ThreadListAnswer};
    let home = home(Scripted::default());
    testing::resident(&home.sanctum, me()).await;
    with_ada(&home).await;
    let retired = async || {
        let list = admitted::<ThreadList>(&home, me(), "l", &json!({})).await;
        let listed = ThreadHandlers::list(&*home.aqua, list).await.unwrap();
        let ThreadListAnswer::Threads { threads, .. } = listed;
        threads[0].retired
    };
    assert_eq!(retired().await, None);
    sets(&home, json!({ "name": "ada", "retired": true })).await;
    assert_eq!(retired().await, Some(true));
    sets(&home, json!({ "name": "ada", "retired": false })).await;
    assert_eq!(retired().await, None);
}

/// A thread of `me`'s with Ada, who is of their crew.
async fn with_ada(home: &Home) -> ThreadId {
    sets(home, json!({ "name": "ada", "text": "You are Ada." })).await;
    let with = json!({ "title": "Sums", "member": "ada" });
    let made = admitted::<ThreadCreate>(home, me(), "t1", &with).await;
    let made = ThreadHandlers::create(&*home.aqua, made).await;
    let ThreadCreateAnswer::Created { thread } = made.unwrap();
    thread
}

/// Has `name` of `me`'s crew be at `revision`, whether or not that is there.
async fn is_at(home: &Home, name: &'static str, revision: u64) {
    let written = home.sanctum.store().write(Lane::Normal, move |tx| {
        let rows = tx.athanor(&arca::testkit::athanor(tx, athanor_of(me())));
        aqua::testkit::crew_is_at(&rows, name, revision)
    });
    written.await.unwrap();
}

/// Who of the crew answers the turn that is the `nth` of `thread`. A home that
/// is kept in a file answers in its own time, so it is waited for.
async fn answers(home: &Home, thread: ThreadId, nth: usize) -> Option<String> {
    let caller = person(me());
    let mut events = home.events(&caller, thread, None).await.unwrap();
    let mut turns = BTreeSet::new();
    loop {
        if let ThreadEvent::Turn(turn) = events.next().await.unwrap().data {
            turns.insert(turn.id);
            if turns.len() == nth {
                return turn.member;
            }
        }
    }
}

/// `me` changes what `args` says of one of their crew, and leaves the rest.
async fn sets(home: &Home, mut args: serde_json::Value) {
    let looks = json!({ "name": args["name"] });
    let looks = admitted::<CrewInspect>(home, me(), "i", &looks).await;
    let stands = CrewHandlers::inspect(&*home.aqua, looks).await.ok();
    let stands = stands.map(|CrewInspectAnswer::Crew { crew }| crew);
    args["seen"] = stands.as_ref().map_or(0, |it| it.revision).into();
    if let (None, Some(text)) = (args.get("text"), stands.and_then(|it| it.text)) {
        args["text"] = text.into();
    }
    let call = admitted::<CrewSet>(home, me(), "s", &args).await;
    let set = CrewHandlers::set(&*home.aqua, call).await;
    assert!(matches!(set, Ok(CrewSetAnswer::Set { .. })), "{args}");
}

#[tokio::test]
async fn what_comes_for_a_thread_that_does_not_read_is_said_there_once_it_does() {
    for (what, consumer, table, says) in [
        (Comes::Fires, "aqua.wake", "aqua_threads", "Good morning"),
        (
            Comes::Pressed,
            "aqua.wake",
            "aqua_threads",
            "pressed the button",
        ),
        (Comes::Built, "aqua.work", "aqua_turns", "is built"),
    ] {
        let place = Place::new();
        let (home, lease) = opens(&place);
        testing::resident(&home.sanctum, me()).await;
        let thread = workspace(&home).await;
        comes(&home, thread, what).await;
        closes(home, lease).await;

        let stands_at = |at: i64| by_hand(&place.0, &format!("UPDATE {table} SET at = {at}"));
        stands_at(-1);
        let (home, lease) = opens(&place);
        let heard = delivers(&home.aqua, consumer).await;
        assert!(
            matches!(heard, Ok(Delivery::Failed(_, 1))),
            "{what:?}: {heard:?}"
        );
        closes(home, lease).await;

        stands_at(1);
        let (home, _lease) = opens(&place);
        hears(&home, consumer).await;
        let caller = person(me());
        let mut events = home.events(&caller, thread, None).await.unwrap();
        // A home that is kept in a file answers in its own time.
        while !in_a_word(events.next().await.unwrap()).1.contains(says) {}
    }
}
