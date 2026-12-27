// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Where a turn may act, for a first call and for one made again under its
//! key: a seat says that its person may be in a thread, and not that this
//! turn was asked to act there.

use arca::EitherRead;
use prima::{Reason, SharedThreadId, ThreadId};
use sanctum::IDEMPOTENCY_RETENTION_MS;
use sanctum::ops::{SharedThreadHandlers, SharedThreadRemove};

use super::*;

/// What draws in the thread it names, as an owner whose operations name one.
pub(super) struct Draw;

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct DrawArgs {
    thread: ThreadRef,
}

impl Bounded for DrawArgs {
    fn check(&self) -> Result<(), OutOfBounds> {
        Ok(())
    }
}

impl Operation for Draw {
    const NAME: OpName = OpName::declared("test.draw");
    const DECL: &'static OpDecl = &{
        let planes = &[Plane::External, Plane::Run, Plane::Turn];
        let mut decl = declared(Self::NAME, Effect::Write, planes, None);
        decl.scope = ScopeClass::Thread;
        decl
    };
    type Args = DrawArgs;
    type Answer = String;

    fn thread(args: &DrawArgs) -> Option<ThreadRef> {
        Some(args.thread)
    }
}

const ELSEWHERE: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("not_found"),
    "There is nothing here.",
);

/// The one door of this owner: `place` is compared with the thread before
/// anything is opened.
fn compared(thread: ThreadRef, place: Option<Place>) -> Result<(), Refusal> {
    match place {
        Some(place) if !place.is_of(thread) => Err(ELSEWHERE),
        Some(_) | None => Ok(()),
    }
}

/// What happens between the Gate's yes and the owner's transaction.
type Meanwhile = Box<dyn FnOnce() -> BoxFuture<'static, ()> + Send>;

fn nothing() -> Meanwhile {
    Box::new(|| Box::pin(async {}))
}

impl Home {
    /// Draws, or is told that it was drawn before.
    async fn draws(&self, caller: &Caller, raw: RawCall, meanwhile: Meanwhile) -> Outcome {
        let gate = self.sanctum.gate();
        let (store, again) = (self.sanctum.store().clone(), self.sanctum.store().clone());
        // Only one of the two is called.
        let meanwhile = Arc::new(Mutex::new(Some(meanwhile)));
        let between = meanwhile.clone();
        let first = move |call: Admitted<Draw>| -> BoxFuture<'static, Result<String, Refusal>> {
            Box::pin(async move {
                let wait = meanwhile.lock().unwrap().take().unwrap()();
                wait.await;
                let drawn = store.write(Lane::Normal, move |tx| {
                    let thread = call.args().thread;
                    compared(thread, call.place(tx)?)?;
                    match thread {
                        ThreadRef::Own(_) => drop(call.enter(tx)?),
                        ThreadRef::Shared(thread) => drop(call.seat(tx, thread)?),
                    }
                    Ok::<_, Refusal>("drawn".to_owned())
                });
                drawn.await
            })
        };
        let repeat = move |call: Repeat<Draw>| -> BoxFuture<'static, Result<String, Refusal>> {
            Box::pin(async move {
                let wait = between.lock().unwrap().take().unwrap()();
                wait.await;
                let kept = again.read(move |tx| {
                    let thread = call.args().thread;
                    compared(thread, call.place(tx)?)?;
                    let is_there = match (thread, call.read(tx)?) {
                        (ThreadRef::Own(_), EitherRead::Athanor(_)) => true,
                        (ThreadRef::Shared(_), EitherRead::Shared(_)) => true,
                        (ThreadRef::Own(_) | ThreadRef::Shared(_), _) => false,
                    };
                    assert!(is_there);
                    // Where it is kept: among its caller's own.
                    drop(call.enter(tx)?);
                    Ok::<_, Refusal>("drawn before".to_owned())
                });
                kept.await
            })
        };
        gate.answer::<Draw>(caller, raw, first, repeat).await
    }

    /// The one who calls gives up their seat in `thread`.
    fn leaving(&self, caller: &Caller, thread: SharedThreadId) -> Meanwhile {
        let (sanctum, caller) = (self.sanctum.clone(), caller.clone());
        Box::new(move || {
            Box::pin(async move {
                let args = json!({ "thread": thread, "person": person_of(&caller) });
                let gate = sanctum.gate();
                let call = gate.admit::<SharedThreadRemove>(&caller, raw(args)).await;
                let left = SharedThreadHandlers::remove(&*sanctum, call.unwrap()).await;
                left.unwrap();
            })
        })
    }

    /// A turn of `person` that goes on at `place`, as it calls.
    fn turn(&self, person: PersonId, number: u8, place: Place) -> (TurnId, Caller) {
        let turn = TurnId::mint(1, [number; 10]);
        self.open.turns.lock().unwrap().insert((turn, 1));
        self.open.places.lock().unwrap().insert(turn, place);
        let claim = TurnClaim::new(turn, Generation::FIRST, person, None);
        (turn, Caller::Turn(claim))
    }
}

fn own(number: u8) -> ThreadId {
    ThreadId::mint(1, [number; 10])
}

fn in_thread(thread: impl Into<Named>) -> Value {
    let Named(thread) = thread.into();
    json!({ "thread": thread })
}

/// A thread's id, of either kind.
struct Named(String);

impl From<ThreadId> for Named {
    fn from(thread: ThreadId) -> Self {
        Self(thread.to_string())
    }
}

impl From<SharedThreadId> for Named {
    fn from(thread: SharedThreadId) -> Self {
        Self(thread.to_string())
    }
}

fn said(answered: Outcome) -> String {
    serde_json::from_str(answered.unwrap().answer.get()).unwrap()
}

fn elsewhere() -> (Class, String, Stage) {
    at(Class::NotFound, "not_found", Stage::Handler)
}

fn ended() -> (Class, String, Stage) {
    at(Class::Stale, "execution_superseded", Stage::Who)
}

fn unseated() -> (Class, String, Stage) {
    at(Class::NotFound, "not_found", Stage::Where)
}

#[test]
fn a_place_is_a_turns_own_thread_and_the_one_it_was_asked_beside() {
    let [there, other] = [3, 4].map(|number| SharedThreadId::mint(1, [number; 10]));
    let place = Place::new(own(1), Some(there));
    assert_eq!((place.thread(), place.beside()), (own(1), Some(there)));
    assert!(place.is_of(ThreadRef::Own(own(1))));
    assert!(place.is_of(ThreadRef::Shared(there)));
    assert!(!place.is_of(ThreadRef::Own(own(2))));
    assert!(!place.is_of(ThreadRef::Shared(other)));
    let alone = Place::new(own(1), None);
    assert!(alone.is_of(ThreadRef::Own(own(1))));
    assert!(!alone.is_of(ThreadRef::Shared(there)));
}

#[tokio::test]
async fn a_turn_acts_where_it_was_asked_and_nowhere_else_its_person_sits() {
    let home = home();
    let me = home.alice().await;
    let person = person_of(&me);
    let there = home.makes(&me, "Studio").await;
    let other = home.makes(&me, "Garden").await;
    // Its person may name any thread of theirs and any they sit in.
    for thread in [
        in_thread(own(1)),
        in_thread(own(2)),
        in_thread(there),
        in_thread(other),
    ] {
        assert_eq!(said(home.draws(&me, raw(thread), nothing()).await), "drawn");
    }

    let (_, beside) = home.turn(person, 1, Place::new(own(1), Some(there)));
    for thread in [in_thread(own(1)), in_thread(there)] {
        assert_eq!(
            said(home.draws(&beside, raw(thread), nothing()).await),
            "drawn"
        );
    }
    for thread in [in_thread(own(2)), in_thread(other)] {
        let refused = home.draws(&beside, raw(thread), nothing()).await;
        assert_eq!(why(refused), elsewhere());
    }
    let (_, alone) = home.turn(person, 2, Place::new(own(1), None));
    assert_eq!(
        said(home.draws(&alone, raw(in_thread(own(1))), nothing()).await),
        "drawn"
    );
    let refused = home.draws(&alone, raw(in_thread(there)), nothing()).await;
    assert_eq!(why(refused), elsewhere());

    // One whose owner does not say where, and an attempt of a run, are never
    // taken for a person, who may be anywhere.
    let (turn, nowhere) = home.turn(person, 3, Place::new(own(1), None));
    home.open.places.lock().unwrap().remove(&turn);
    let run = RunId::mint(1, [1; 10]);
    home.open.runs.lock().unwrap().insert((run, 1));
    let attempt = Caller::Run(RunClaim::new(run, Generation::FIRST, person, None));
    for caller in [&nowhere, &attempt] {
        let refused = home.draws(caller, raw(in_thread(own(1))), nothing()).await;
        assert_eq!(why(refused), ended());
    }
}

/// The Gate let each in, and what it stood on was gone as it came to write.
#[tokio::test]
async fn a_turn_that_ended_and_a_seat_that_was_lost_since_draw_nothing() {
    let home = home();
    let me = home.alice().await;
    let person = person_of(&me);
    let there = home.makes(&me, "Studio").await;
    let place = Place::new(own(1), Some(there));

    let (turn, step) = home.turn(person, 1, place);
    let turns = home.open.turns.clone();
    let ends: Meanwhile = Box::new(move || {
        turns.lock().unwrap().remove(&(turn, 1));
        Box::pin(async {})
    });
    assert_eq!(
        why(home.draws(&step, raw(in_thread(there)), ends).await),
        ended()
    );

    // Taken over: the turn goes on, and this step of it does not.
    let (turn, step) = home.turn(person, 2, place);
    let turns = home.open.turns.clone();
    let taken: Meanwhile = Box::new(move || {
        let mut turns = turns.lock().unwrap();
        turns.remove(&(turn, 1));
        turns.insert((turn, 2));
        Box::pin(async {})
    });
    assert_eq!(
        why(home.draws(&step, raw(in_thread(own(1))), taken).await),
        ended()
    );

    let (_, step) = home.turn(person, 3, place);
    let leaves = home.leaving(&me, there);
    assert_eq!(
        why(home.draws(&step, raw(in_thread(there)), leaves).await),
        unseated()
    );
    // It goes on where it needs no seat.
    assert_eq!(
        said(home.draws(&step, raw(in_thread(own(1))), nothing()).await),
        "drawn"
    );
}

/// A repeat gets what a first call would: a refusal, and nothing of what
/// was answered.
#[tokio::test]
async fn a_repeat_is_let_in_as_the_first_call_was() {
    let home = home();
    let me = home.alice().await;
    let person = person_of(&me);
    let there = home.makes(&me, "Studio").await;
    let other = home.makes(&me, "Garden").await;
    let place = Place::new(own(1), Some(there));
    let shared = || keyed("shared", in_thread(there));
    let mine = || keyed("mine", in_thread(own(1)));

    let (turn, step) = home.turn(person, 1, place);
    for call in [&shared as &dyn Fn() -> RawCall, &mine] {
        assert_eq!(said(home.draws(&step, call(), nothing()).await), "drawn");
        assert_eq!(
            said(home.draws(&step, call(), nothing()).await),
            "drawn before"
        );
    }

    // Another turn of the same person, asked elsewhere: they sit in the
    // thread, and it was never asked there.
    let (_, astray) = home.turn(person, 2, Place::new(own(2), Some(other)));
    for call in [&shared as &dyn Fn() -> RawCall, &mine] {
        assert_eq!(
            why(home.draws(&astray, call(), nothing()).await),
            elsewhere()
        );
    }
    // One that was asked at the same place is told.
    let (_, along) = home.turn(person, 3, place);
    assert_eq!(
        said(home.draws(&along, shared(), nothing()).await),
        "drawn before"
    );

    // The turn ends as it asks again, and then had ended before.
    let turns = home.open.turns.clone();
    let ends: Meanwhile = Box::new(move || {
        turns.lock().unwrap().remove(&(turn, 1));
        Box::pin(async {})
    });
    assert_eq!(why(home.draws(&step, shared(), ends).await), ended());
    for call in [&shared as &dyn Fn() -> RawCall, &mine] {
        assert_eq!(why(home.draws(&step, call(), nothing()).await), ended());
    }

    // The seat is lost as it asks again, and then was lost before.
    let leaves = home.leaving(&me, there);
    assert_eq!(why(home.draws(&along, shared(), leaves).await), unseated());
    assert_eq!(
        why(home.draws(&along, shared(), nothing()).await),
        unseated()
    );
    assert_eq!(
        said(home.draws(&along, mine(), nothing()).await),
        "drawn before"
    );
}

/// The Gate knows a key for as long as an owner keeps what it answered.
#[tokio::test]
async fn a_key_is_known_for_as_long_as_its_answer_is_kept() {
    assert_eq!(IDEMPOTENCY_RETENTION_MS, 30 * 86_400_000);
    let home = home();
    let person = person_of(&home.alice().await);
    let (_, step) = home.turn(person, 1, Place::new(own(1), None));
    let call = || keyed("mine", in_thread(own(1)));
    assert_eq!(said(home.draws(&step, call(), nothing()).await), "drawn");
    home.clock.advance_ms(IDEMPOTENCY_RETENTION_MS);
    assert_eq!(
        said(home.draws(&step, call(), nothing()).await),
        "drawn before"
    );
}
