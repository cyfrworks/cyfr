// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A row that does not read is no row that is gone: what comes for it is owed
//! until it reads again.

use std::collections::BTreeSet;

use aqua::ops::thread::ThreadEvent;
use aqua::ops::{
    CrewHandlers, CrewSet, CrewSetAnswer, ThreadCreate, ThreadCreateAnswer, ThreadHandlers,
};
use aqua::testkit::delivers;
use arca::testkit::by_hand;
use arca::{Delivery, LeaseKeeper};
use prima::{Actor, Catalog, EntryRef, RunId, ThreadId, ThreadRef};
use sanctum::testing::{self, Parts, person};
use serde_json::json;

use super::assistant::{admitted, hears, owes, schedule, workspace};
use super::pressed::{acts, controls, draws};
use super::seed::{Place, Release};
use super::turns::{Home, in_a_word, me, turn};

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

/// Nobody answers for one of the crew who is there and does not read: what
/// their person says in that one's thread is refused, and kept with them. In
/// the thread of one who is retired their Aqua answers, and says that it does.
#[tokio::test]
async fn one_of_the_crew_who_does_not_read_is_answered_for_by_nobody() {
    let place = Place::new();
    let (home, lease) = opens(&place);
    testing::resident(&home.sanctum, me()).await;
    sets(
        &home,
        json!({ "name": "ada", "seen": 0, "text": "You are Ada." }),
    )
    .await;
    let caller = person(me());
    let with = json!({ "title": "Sums", "member": "ada" });
    let thread = admitted::<ThreadCreate>(&home, me(), "t1", &with).await;
    let thread = ThreadHandlers::create(&*home.aqua, thread).await;
    let ThreadCreateAnswer::Created { thread } = thread.unwrap();
    closes(home, lease).await;

    let brain = |brain: &str| {
        let sql = format!("UPDATE aqua_crew_revisions SET brain = {brain} WHERE name = 'ada'");
        by_hand(&place.0, &sql);
    };
    brain("'{}'");
    let (home, lease) = opens(&place);
    let says = json!({ "body": "2+2?", "thread": thread });
    let refused = home.send(&caller, "k1", says.clone()).await.unwrap_err();
    assert_eq!(refused.refusal().reason.as_str(), "crew_unreadable");
    assert!(home.begun().is_none());
    closes(home, lease).await;

    brain("NULL");
    let (home, _lease) = opens(&place);
    home.send(&caller, "k2", says).await.unwrap();
    assert_eq!(answers(&home, thread, 1).await.as_deref(), Some("ada"));
    home.stop(me(), thread).await.unwrap();
    sets(
        &home,
        json!({ "name": "ada", "seen": 1, "text": "You are Ada.", "retired": true }),
    )
    .await;
    let more = json!({ "body": "And 3+3?", "thread": thread });
    home.send(&caller, "k3", more).await.unwrap();
    assert_eq!(answers(&home, thread, 2).await, None);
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

/// `me` changes their crew.
async fn sets(home: &Home, args: serde_json::Value) {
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
