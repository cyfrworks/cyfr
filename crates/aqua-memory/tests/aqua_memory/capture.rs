// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is written down of what was said and done, and what is passed.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use aqua_core::{CapturedMessage, CapturedTurn, MessageKind};
use aqua_memory::ops::memory::RememberedKind;
use aqua_memory::testkit::{FakeCaptureSource, FakeRuns, drawn_from, message_of, run_ended};
use aqua_memory::{AquaMemory, CaptureScope, CaptureSource};
use arca::{AthanorGrant, Delivery, Lane, WriteTx};
use opus::{Origin, RunEnd, RunView};
use prima::json::Value;
use prima::{Class, MessageId, Reason, Refusal, RunId, ScopeId, ScopeSet, Seq, TurnId};
use sanctum::testing::{numbered, people};
use serde_json::json;

use crate::support::*;

#[tokio::test]
async fn a_message_is_read_from_its_own_scope_alone() {
    let home = Home::new().await;
    let said = message_of(1, "Hi", ScopeSet::new());
    let shared = ScopeId::Shared(studio());
    let source: Arc<dyn CaptureSource> =
        Arc::new(FakeCaptureSource::default().message(shared, said.clone()));
    let read = home.sanctum.store().write(Lane::Normal, move |tx| {
        let grant = arca::testkit::athanor(tx, mine());
        let seat = arca::testkit::seated(tx, studio(), me());
        let in_thread = source.message(tx, CaptureScope::Shared(&seat), message_id(1))?;
        let in_own = source.message(tx, CaptureScope::Athanor(&grant), message_id(1))?;
        Ok::<_, Refusal>((in_thread, in_own))
    });
    assert_eq!(read.await, Ok((Some(said), None)));
}

#[tokio::test]
async fn what_was_said_and_done_is_found_by_whoever_may_open_it() {
    let home = Home::new().await;
    let shared = ScopeId::Shared(studio());
    let aqua = CapturedMessage {
        kind: MessageKind::Aqua,
        ..message_of(2, "The dentist is on Monday", ScopeSet::new())
    };
    let ended = run(
        RunEnd::Completed(Value::Text("Dentist weather: rain".to_owned())),
        ScopeSet::new(),
    );
    let ran = ended.id;
    let source = FakeCaptureSource::default()
        .message(own(), message_of(1, "Book a dentist", ScopeSet::new()))
        .message(own(), aqua)
        .message(shared, message_of(3, "Any good dentist?", ScopeSet::new()))
        .turn(own(), turn(1, "Looked for a dentist", ScopeSet::new()));
    let memory = home.memory_with(source, FakeRuns::default().run(own(), ended));
    home.says(own(), [message_id(1), message_id(2)]).await;
    home.says(shared, [message_id(3)]).await;
    home.ends_turn(turn_id(), 1).await;
    home.commits(move |tx| {
        let grant = arca::testkit::athanor(tx, mine());
        run_ended(&tx.athanor(&grant), ran)
    })
    .await;
    memory.catches_up().await.unwrap();

    let caller = sanctum::testing::person(me());
    let (memories, _) = home.recalls(&memory, &caller, "dentist").await;
    let mut met: Vec<_> = memories
        .into_iter()
        .map(|it| (it.text, it.kind, it.thread, it.memory))
        .collect();
    met.sort_by(|a, b| a.0.cmp(&b.0));
    let of = |text: &str, kind, thread, id: String| (text.to_owned(), kind, thread, id);
    let (one, two) = (message_id(1).to_string(), message_id(2).to_string());
    let three = message_id(3).to_string();
    let expected = [
        of(
            "Any good dentist?",
            RememberedKind::Person,
            Some(studio()),
            three,
        ),
        of("Book a dentist", RememberedKind::Person, None, one),
        of(
            "Looked for a dentist",
            RememberedKind::Turn,
            None,
            turn_id().to_string(),
        ),
        of("The dentist is on Monday", RememberedKind::Aqua, None, two),
        of(
            "r:local.weather:1.0.0 today returned: Dentist weather: rain",
            RememberedKind::Run,
            None,
            ran.to_string(),
        ),
    ];
    assert!(met == expected);

    // Someone else who sits there finds what was said there, and no more.
    let other = people().seated[1];
    let theirs = home.texts(&memory, other, "dentist").await;
    assert_eq!(theirs, ["Any good dentist?"]);
    let nobody = home.texts(&memory, people().administrator, "dentist").await;
    assert_eq!(nobody, Vec::<String>::new());
}

/// What is written down and the place it is written down from are one
/// commit, and it is findable only once it is published.
#[tokio::test]
async fn a_capture_is_whole_before_anything_is_made_of_it() {
    let home = Home::new().await;
    let source = FakeCaptureSource::default()
        .message(own(), message_of(1, "Buy  oat\nmilk", ScopeSet::new()));
    let memory = home.memory(source);
    home.says(own(), [message_id(1)]).await;
    // Nothing is published that was not captured, whoever is first.
    memory.publishes().await.unwrap();
    assert_eq!(memory.captures().await, Ok(Delivery::Passed(Seq(1))));
    assert_eq!(memory.captures().await, Ok(Delivery::Idle));
    assert!(home.texts(&memory, me(), "milk").await.is_empty());
    let (listed, _) = home.lists(&memory, me(), json!({})).await.unwrap();
    assert!(listed.is_empty());
    memory.publishes().await.unwrap();
    assert_eq!(home.texts(&memory, me(), "milk").await, ["Buy oat milk"]);
}

/// A source that is in trouble until it is not.
pub(crate) struct Troubled {
    pub(crate) is_down: Arc<AtomicBool>,
    pub(crate) source: FakeCaptureSource,
}

impl Troubled {
    fn up(&self) -> Result<(), Refusal> {
        const DOWN: Refusal = Refusal::new(
            Class::Internal,
            Reason::new("down"),
            "Something went wrong.",
        );
        if self.is_down.load(Ordering::Relaxed) {
            Err(DOWN)
        } else {
            Ok(())
        }
    }
}

impl CaptureSource for Troubled {
    fn message<'x>(
        &self,
        tx: &WriteTx<'x>,
        scope: CaptureScope<'_, 'x>,
        id: MessageId,
    ) -> Result<Option<CapturedMessage>, Refusal> {
        self.up()?;
        CaptureSource::message(&self.source, tx, scope, id)
    }

    fn turn<'x>(
        &self,
        tx: &WriteTx<'x>,
        grant: &AthanorGrant<'x>,
        id: TurnId,
    ) -> Result<Option<CapturedTurn>, Refusal> {
        self.up()?;
        CaptureSource::turn(&self.source, tx, grant, id)
    }
}

#[tokio::test]
async fn a_record_that_could_not_be_captured_is_owed_again() {
    let home = Home::new().await;
    let is_down = Arc::new(AtomicBool::new(true));
    let source = Troubled {
        is_down: is_down.clone(),
        source: FakeCaptureSource::default()
            .message(own(), message_of(1, "Oat milk", ScopeSet::new())),
    };
    let memory = AquaMemory::scripted(home.sanctum.clone(), source, FakeRuns::default());
    let memory = Arc::new(memory);
    home.says(own(), [message_id(1)]).await;
    assert_eq!(memory.captures().await, Ok(Delivery::Failed(Seq(1), 1)));
    assert_eq!(memory.captures().await, Ok(Delivery::Failed(Seq(1), 2)));
    is_down.store(false, Ordering::Relaxed);
    assert_eq!(memory.captures().await, Ok(Delivery::Passed(Seq(1))));
    memory.publishes().await.unwrap();
    assert_eq!(home.texts(&memory, me(), "milk").await, ["Oat milk"]);
}

#[tokio::test]
async fn what_is_gone_or_is_nobodys_any_more_is_passed() {
    let home = Home::new().await;
    let shared = ScopeId::Shared(studio());
    let source = FakeCaptureSource::default()
        .message(shared, message_of(1, "Said in the studio", ScopeSet::new()))
        .message(own(), message_of(4, "  \n", ScopeSet::new()))
        .message(
            own(),
            message_of(5, "Said by no guest of ours", ScopeSet::new()),
        );
    let memory = home.memory(source);
    for seated in people().seated {
        home.rights.unseat(seated, studio());
    }
    home.says(shared, [message_id(1)]).await;
    // One that was deleted since, one that says nothing, a turn and a run
    // that are not there.
    home.says(own(), [message_id(9), message_id(4)]).await;
    home.ends_turn(turn_id(), 1).await;
    home.commits(|tx| {
        let grant = arca::testkit::athanor(tx, mine());
        run_ended(
            &tx.athanor(&grant),
            run(RunEnd::Stopped, ScopeSet::new()).id,
        )
    })
    .await;
    for seq in 1..=5 {
        assert_eq!(memory.captures().await, Ok(Delivery::Passed(Seq(seq))));
    }
    // A person the home lets in no more has nothing written down.
    sanctum::testing::deny(&home.sanctum, me()).await;
    home.says(own(), [message_id(5)]).await;
    // The denial is a record too, and so is that it took authority away. Neither
    // is Memory's.
    assert_eq!(memory.captures().await, Ok(Delivery::Passed(Seq(8))));
    memory.publishes().await.unwrap();
    home.rights.seat_again(people().seated[1], studio());
    let there = home.texts(&memory, people().seated[1], "studio").await;
    assert_eq!(there, Vec::<String>::new());
    // The Gate of a test's home lets them ask all the same.
    assert!(home.texts(&memory, me(), "guest").await.is_empty());
}

/// A turn that waits is forgotten, goes on from its card, waits once more and
/// ends for good: nothing of it is remembered, however often it is heard of.
#[tokio::test]
async fn a_turn_that_was_forgotten_stays_forgotten() {
    let home = Home::new().await;
    let of = |turn| home.memory(FakeCaptureSource::default().turn(own(), turn));
    home.ends_turn(turn_id(), 1).await;
    let first = of(waiting(1, "Called note.add. Waits.", ScopeSet::new()));
    first.catches_up().await.unwrap();
    let this = || json!({ "memory": turn_id().to_string() });
    assert_eq!(home.forgets(&first, me(), this()).await, Ok(true));
    for goes_on in [
        waiting(2, "Called note.add. Waits.", ScopeSet::new()),
        turn(3, "Called note.add. Answered.", ScopeSet::new()),
    ] {
        home.ends_turn(turn_id(), goes_on.revision.0).await;
        let again = of(goes_on);
        again.catches_up().await.unwrap();
        assert!(home.texts(&again, me(), "note").await.is_empty());
        let (listed, _) = home.lists(&again, me(), json!({})).await.unwrap();
        assert!(listed.is_empty());
        assert_eq!(home.forgets(&again, me(), this()).await, Ok(false));
    }
}

/// A schedule's run asks others for what it says, and says one thing. Each of
/// those was waited for by the run that asked.
#[tokio::test]
async fn what_a_schedules_run_asked_others_for_is_not_remembered() {
    for origin in [Origin::Schedule, Origin::Webhook] {
        let home = Home::new().await;
        let returned = |text: &str| RunEnd::Completed(Value::Text(text.to_owned()));
        let ran = |number, parent, end| RunView {
            id: RunId::mint(1, numbered(number)),
            origin,
            parent,
            ..run(end, ScopeSet::new())
        };
        let whole = ran(1, None, returned("Good morning. Rain at noon."));
        let part = |number| ran(number, Some(whole.id), returned("rain rain rain"));
        let failed = ran(4, Some(whole.id), RunEnd::Uncertain);
        let runs = [part(2), part(3), failed, whole.clone()];
        let ids = runs.each_ref().map(|run| run.id);
        let runs = runs
            .into_iter()
            .fold(FakeRuns::default(), |all, run| all.run(own(), run));
        let memory = home.memory_with(FakeCaptureSource::default(), runs);
        home.commits(move |tx| {
            let grant = arca::testkit::athanor(tx, mine());
            let rows = tx.athanor(&grant);
            ids.into_iter().try_for_each(|id| run_ended(&rows, id))
        })
        .await;
        memory.catches_up().await.unwrap();
        let (listed, _) = home.lists(&memory, me(), json!({})).await.unwrap();
        let texts: Vec<_> = listed.into_iter().map(|it| it.text).collect();
        let of = |what: &str| format!("r:local.weather:1.0.0 today {what}");
        let said = of("returned: Good morning. Rain at noon.");
        assert_eq!(texts, [said, of("may or may not have been done.")]);
    }
}

/// What a person said about the weather, among ten times the weather was
/// asked for and one time that failed: a question of theirs is remembered as
/// what was said.
#[tokio::test]
async fn what_was_said_is_not_buried_under_runs_that_say_nothing() {
    let home = Home::new().await;
    let said = "We called off the boat trip because the weather in Lisbon was awful, and Ada \
                said she would rather go in the spring";
    let ran = |number, end| RunView {
        id: RunId::mint(1, numbered(number)),
        origin: Origin::Interactive,
        ..run(end, ScopeSet::new())
    };
    let done = || RunEnd::Completed(Value::Text("ok".to_owned()));
    let mut runs: Vec<_> = (1..=10).map(|number| ran(number, done())).collect();
    runs.push(ran(11, RunEnd::Uncertain));
    let ids: Vec<_> = runs.iter().map(|run| run.id).collect();
    let runs = runs
        .into_iter()
        .fold(FakeRuns::default(), |all, run| all.run(own(), run));
    let source = FakeCaptureSource::default().message(own(), message_of(1, said, ScopeSet::new()));
    let memory = home.memory_with(source, runs);
    home.says(own(), [message_id(1)]).await;
    home.commits(move |tx| {
        let grant = arca::testkit::athanor(tx, mine());
        let rows = tx.athanor(&grant);
        ids.into_iter().try_for_each(|id| run_ended(&rows, id))
    })
    .await;
    memory.catches_up().await.unwrap();
    let uncertain = "r:local.weather:1.0.0 today may or may not have been done.";
    assert_eq!(
        home.texts(&memory, me(), "weather").await,
        [said, uncertain]
    );
    let (listed, _) = home.lists(&memory, me(), json!({})).await.unwrap();
    assert_eq!(listed.len(), 2);
}

/// A turn that goes on from a card ends again, and is remembered as it
/// ended last. An older end is not learned after a later one.
#[tokio::test]
async fn a_turn_that_ends_again_is_remembered_once() {
    let home = Home::new().await;
    let of = |revision, text, sources| {
        home.memory(FakeCaptureSource::default().turn(own(), turn(revision, text, sources)))
    };
    home.ends_turn(turn_id(), 1).await;
    let first = of(1, "Waits for a dentist", ScopeSet::new());
    first.catches_up().await.unwrap();
    assert_eq!(
        home.texts(&first, me(), "dentist").await,
        ["Waits for a dentist"]
    );

    home.ends_turn(turn_id(), 2).await;
    let again = of(2, "Booked the dentist", drawn_from([studio()]));
    assert_eq!(again.captures().await, Ok(Delivery::Passed(Seq(2))));
    // What it says now was drawn from more, so the old words are not shown
    // until the new ones are.
    assert!(home.texts(&again, me(), "dentist").await.is_empty());
    again.publishes().await.unwrap();
    assert_eq!(
        home.texts(&again, me(), "dentist").await,
        ["Booked the dentist"]
    );

    home.ends_turn(turn_id(), 3).await;
    first.catches_up().await.unwrap();
    assert_eq!(
        home.texts(&first, me(), "dentist").await,
        ["Booked the dentist"]
    );
}
