// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a right is good for after the Gate gave it: the same call made
//! again, a run or a turn that was taken over, and a session that ended.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, MutexGuard};

use arca::{Lane, ScopedRead};
use prima::op::{Bounded, CallerClass, Door, Effect, OutOfBounds, Reduces, Replay, ScopeClass};
use prima::task::{BoxFuture, Token};
use prima::{
    Catalog, Class, Generation, OpDecl, OpName, Operation, PersonId, Plane, Reason, Refusal, RunId,
    ScopeId, ScopeSet, SharedThreadId, Stage, StandingId, Stream, ThreadRef, TurnId,
};
use sanctum::ops::{SystemCards, VaultPut};
use sanctum::testing::{self, AllowGate, Decisions, Fences, Parts, Rights, Signatures, people};
use sanctum::{
    Admitted, CallKey, Caller, Event, Grant, Items, Outcome, RawCall, RawSubject, Repeat, RunClaim,
    Sanctum, Source, Subscription, TurnClaim, unrepeatable,
};
use serde_json::json;
use serde_json::value::{RawValue, to_raw_value};

#[derive(serde::Deserialize)]
struct Text {
    text: String,
}

impl Bounded for Text {
    fn check(&self) -> Result<(), OutOfBounds> {
        Ok(())
    }
}

/// An operation of a test's own, on every plane: it writes a note and
/// answers its number.
macro_rules! writes_a_note {
    ($type:ident, $name:literal, $replay:expr) => {
        struct $type;

        impl Operation for $type {
            const NAME: OpName = OpName::declared($name);
            const DECL: &'static OpDecl = &OpDecl {
                name: Self::NAME,
                owner: "test",
                effect: Effect::Write,
                planes: &[Plane::External, Plane::Run, Plane::Turn],
                turn_card: None,
                caller: CallerClass::Any,
                scope: ScopeClass::Athanor,
                kernel_only: false,
                door: Door::Sync,
                fresh: None,
                replay: $replay,
                reduces_authority: Reduces::No,
                gives_room: false,
                recorded: true,
                resource: None,
                labels: &[],
                worded: &[],
                as_written: &[],
                whether: &[],
                summary: "",
                args_schema: None,
                title: "Act",
                sentence: None,
            };
            type Args = Text;
            type Answer = usize;

            fn thread(_args: &Text) -> Option<ThreadRef> {
                None
            }
        }
    };
}
writes_a_note!(Note, "note.write", Replay::Keyed);
writes_a_note!(Safe, "note.again", Replay::Safe);
writes_a_note!(Never, "note.once", Replay::Never);

/// Who owns the notes. It keeps the number of each under its caller's key.
#[derive(Clone, Default)]
struct Notes(Arc<Mutex<Kept>>);

#[derive(Default)]
struct Kept {
    notes: Vec<(PersonId, String)>,
    by_key: BTreeMap<CallKey, usize>,
}

type Answer = BoxFuture<'static, Result<usize, Refusal>>;

impl Notes {
    fn kept(&self) -> MutexGuard<'_, Kept> {
        self.0.lock().unwrap()
    }

    fn all(&self) -> Vec<(PersonId, String)> {
        self.kept().notes.clone()
    }

    fn write<O: Operation<Args = Text>>(&self, call: &Admitted<O>) -> usize {
        let mut kept = self.kept();
        kept.notes.push((call.person(), call.args().text.clone()));
        let number = kept.notes.len();
        if let Some(key) = call.key() {
            kept.by_key.insert(key.clone(), number);
        }
        number
    }

    fn first<O: Operation<Args = Text>>(&self) -> impl FnOnce(Admitted<O>) -> Answer {
        let notes = self.clone();
        move |call| Box::pin(async move { Ok(notes.write(&call)) })
    }

    fn again(&self) -> impl FnOnce(Repeat<Note>) -> Answer {
        let notes = self.clone();
        move |call| {
            assert_eq!(call.key().person(), call.person());
            let found = notes.kept().by_key.get(call.key()).copied();
            Box::pin(async move { found.ok_or(Repeat::<Note>::unanswerable()) })
        }
    }

    async fn note(&self, sanctum: &Sanctum, caller: &Caller, call: RawCall) -> Outcome {
        let (first, again) = (self.first(), self.again());
        sanctum
            .gate()
            .answer::<Note>(caller, call, first, again)
            .await
    }
}

fn text(text: &str) -> RawCall {
    RawCall::new(to_raw_value(&json!({ "text": text })).unwrap().into())
}

fn keyed(key: &str, said: &str) -> RawCall {
    RawCall {
        idem: Some(key.to_owned()),
        ..text(said)
    }
}

fn why(answered: Outcome) -> (Class, String, Stage) {
    let why = answered.map(drop).unwrap_err();
    assert_eq!(why.card(), None);
    let refusal = why.refusal();
    (
        refusal.class,
        refusal.reason.as_str().to_owned(),
        refusal.stage,
    )
}

fn once(class: Class, reason: &str) -> (Class, String, Stage) {
    (class, reason.to_owned(), Stage::Once)
}

fn home(gate: AllowGate) -> Sanctum {
    let notes = Catalog::default()
        .with::<Note>()
        .with::<Safe>()
        .with::<Never>();
    gate.sanctum(Parts {
        catalog: sanctum::ops::declare(notes),
        ..Parts::default()
    })
}

#[tokio::test]
async fn a_call_made_again_is_answered_what_it_was_and_does_nothing() {
    let decisions = Decisions::default();
    let (sanctum, notes) = (
        home(AllowGate {
            decisions: decisions.clone(),
            ..AllowGate::default()
        }),
        Notes::default(),
    );
    let me = testing::person(people().seated[0]);
    let answer = notes.note(&sanctum, &me, keyed("k1", "one")).await;
    assert_eq!(answer.unwrap().get(), "1");
    let other = notes.note(&sanctum, &me, keyed("k2", "one")).await;
    assert_eq!(other.unwrap().get(), "2");
    let written = decisions.written();
    for _ in 0..2 {
        let again = notes.note(&sanctum, &me, keyed("k1", "one")).await;
        assert_eq!(again.unwrap().get(), "1");
    }
    assert_eq!(notes.all().len(), 2);
    // It is no decision of its own, and what was written of the first says
    // nothing of its answer.
    assert_eq!(decisions.written(), written);
    assert_eq!(written[0].ended, Some(Ok(())));

    // Something else under its key is not the same call.
    let taken = notes.note(&sanctum, &me, keyed("k1", "two")).await;
    assert_eq!(why(taken), once(Class::Conflict, "idempotency_key_reused"));
    // Whoever only admits is told so, and holds nothing it could act with.
    let admitted = sanctum.gate().admit::<Note>(&me, keyed("k1", "one")).await;
    let refused = admitted.map(drop).unwrap_err();
    assert_eq!(refused.refusal().reason.as_str(), "already_answered");
    assert_eq!(notes.all().len(), 2);
}

#[tokio::test]
async fn an_answer_names_whose_rows_it_was_read_from() {
    let (sanctum, notes) = (home(AllowGate::default()), Notes::default());
    let [whose, another, _] = people().seated;
    let (me, own) = (
        testing::person(whose),
        ScopeId::Athanor(testing::athanor_of(whose)),
    );
    // A call that reached its caller's own rows read those, made the first
    // time or again.
    for _ in 0..2 {
        let answered = notes.note(&sanctum, &me, keyed("k1", "one")).await;
        assert_eq!(answered.unwrap().read, ScopeSet::from_iter([own]));
    }
    // What its owner drew on besides is read with them.
    let lent = ScopeId::Athanor(testing::athanor_of(another));
    let first = |call: Admitted<Safe>| -> Answer {
        call.drew_on(lent);
        Box::pin(async { Ok(0) })
    };
    let answered = sanctum
        .gate()
        .answer::<Safe>(&me, text("two"), first, unrepeatable);
    let read = answered.await.unwrap().read;
    assert_eq!(read, ScopeSet::from_iter([own, lent]));
}

/// Whoever is refused has read what the call's owner found before it refused
/// them, and nothing that nobody says it found.
#[tokio::test]
async fn a_refusal_names_what_its_owner_said_it_was_told_from() {
    let (sanctum, notes) = (home(AllowGate::default()), Notes::default());
    let [whose, another, _] = people().seated;
    let (me, lent) = (
        testing::person(whose),
        ScopeId::Athanor(testing::athanor_of(another)),
    );
    for read in [vec![lent], vec![]] {
        let said = read.clone();
        let first = move |call: Admitted<Safe>| -> Answer {
            said.into_iter().for_each(|scope| call.drew_on(scope));
            Box::pin(async { Err(Repeat::<Note>::unanswerable()) })
        };
        let gate = sanctum.gate();
        let refused = gate.answer::<Safe>(&me, text("two"), first, unrepeatable);
        let refused = refused.await.unwrap_err();
        assert_eq!(*refused.read(), ScopeSet::from_iter(read));
    }

    // Refused again under its key, it is told from the same.
    let unanswerable = |finds: Option<ScopeId>| {
        move |call: Admitted<Note>| -> Answer {
            call.drew_on(finds.expect("it is asked once"));
            Box::pin(async { Err(Repeat::<Note>::unanswerable()) })
        }
    };
    let gate = sanctum.gate();
    let mut told = Vec::new();
    for finds in [Some(lent), None] {
        let refused =
            gate.answer::<Note>(&me, keyed("k0", "none"), unanswerable(finds), notes.again());
        told.push(refused.await.unwrap_err());
    }
    assert_eq!(*told[0].read(), ScopeSet::from_iter([lent]));
    assert_eq!(told[0], told[1]);

    // One who may not be told an answer again is told that there was one.
    let first = |call: Admitted<Note>| {
        call.drew_on(lent);
        notes.first()(call)
    };
    let gate = sanctum.gate();
    let answered = gate.answer::<Note>(&me, keyed("k1", "one"), first, notes.again());
    let read = answered.await.unwrap().read;
    let again =
        |_: Repeat<Note>| -> Answer { Box::pin(async { Err(Repeat::<Note>::unanswerable()) }) };
    let refused = gate.answer::<Note>(&me, keyed("k1", "one"), notes.first(), again);
    assert_eq!(*refused.await.unwrap_err().read(), read);
}

/// Whoever is told an answer a second time has read what the first read.
#[tokio::test]
async fn a_repeat_names_every_scope_its_first_was_read_from() {
    let (sanctum, notes) = (home(AllowGate::default()), Notes::default());
    let [whose, another, _] = people().seated;
    let (me, lent) = (
        testing::person(whose),
        ScopeId::Athanor(testing::athanor_of(another)),
    );
    let mut read = Vec::new();
    for _ in 0..3 {
        let writes = notes.first();
        let first = |call: Admitted<Note>| {
            call.drew_on(lent);
            writes(call)
        };
        let gate = sanctum.gate();
        let answered = gate.answer::<Note>(&me, keyed("k1", "one"), first, notes.again());
        read.push(answered.await.unwrap().read);
    }
    let own = ScopeId::Athanor(testing::athanor_of(whose));
    assert_eq!(read, vec![ScopeSet::from_iter([own, lent]); 3]);
    assert_eq!(notes.all().len(), 1);
}

#[tokio::test]
async fn a_repeat_reads_its_callers_own_rows_while_the_right_stands() {
    let me = people().seated[0];
    let rights = Rights::default();
    let sanctum = home(AllowGate {
        rights: rights.clone(),
        ..AllowGate::default()
    });
    let notes = Notes::default();
    let caller = testing::person(me);
    let first = notes.note(&sanctum, &caller, keyed("k1", "one")).await;
    assert!(first.is_ok());

    let store = sanctum.store().clone();
    let reads = |lost: Option<Rights>| {
        let store = store.clone();
        move |call: Repeat<Note>| -> Answer {
            assert_eq!(call.args().text, "one");
            assert_eq!(call.key().given(), "k1");
            // Lost between the decision and the reading.
            if let Some(rights) = lost {
                rights.deny(me);
            }
            Box::pin(async move {
                let scope = store.read(move |tx| Ok::<_, Refusal>(call.read(tx)?.scope()));
                assert_eq!(scope.await?, ScopeId::Athanor(testing::athanor_of(me)));
                Ok(1)
            })
        }
    };
    let gate = sanctum.gate();
    let call = || keyed("k1", "one");
    let read = gate.answer::<Note>(&caller, call(), notes.first(), reads(None));
    assert_eq!(read.await.unwrap().get(), "1");
    let read = gate.answer::<Note>(&caller, call(), notes.first(), reads(Some(rights)));
    assert_eq!(why(read.await).0, Class::Unauthenticated);
    assert_eq!(notes.all().len(), 1);
}

#[tokio::test]
async fn a_call_made_again_while_the_first_is_at_work_waits_for_it() {
    let (sanctum, notes) = (home(AllowGate::default()), Notes::default());
    let me = testing::person(people().seated[0]);
    let (done, held) = Token::new();
    let writes = notes.clone();
    let slow = |call: Admitted<Note>| -> Answer {
        Box::pin(async move {
            let number = writes.write(&call);
            held.cancelled().await;
            Ok(number)
        })
    };
    let first = sanctum
        .gate()
        .answer::<Note>(&me, keyed("k1", "one"), slow, notes.again());
    let second = async {
        let answered = notes.note(&sanctum, &me, keyed("k1", "one")).await;
        // Another key and another person's same key wait for nobody.
        let free = notes.note(&sanctum, &me, keyed("k2", "one")).await;
        assert_eq!(free.unwrap().get(), "2");
        let other = testing::person(people().seated[1]);
        let theirs = notes.note(&sanctum, &other, keyed("k1", "one")).await;
        assert_eq!(theirs.unwrap().get(), "3");
        done.cancel();
        answered
    };
    let (first, second) = tokio::join!(first, second);
    assert_eq!(why(second), once(Class::Unavailable, "call_in_progress"));
    assert_eq!(first.unwrap().get(), "1");
    let again = notes.note(&sanctum, &me, keyed("k1", "one")).await;
    assert_eq!(again.unwrap().get(), "1");
    assert_eq!(notes.all().len(), 3);
}

#[tokio::test]
async fn a_call_that_was_interrupted_is_never_made_again() {
    let (sanctum, notes) = (home(AllowGate::default()), Notes::default());
    let me = testing::person(people().seated[0]);
    let writes = notes.clone();
    let stuck = |call: Admitted<Note>| -> Answer {
        Box::pin(async move {
            writes.write(&call);
            std::future::pending().await
        })
    };
    let first = sanctum
        .gate()
        .answer::<Note>(&me, keyed("k1", "one"), stuck, notes.again());
    tokio::select! {
        biased;
        _ = first => unreachable!("it never answers"),
        () = async {} => {}
    }
    assert_eq!(notes.all().len(), 1);
    for _ in 0..2 {
        let again = notes.note(&sanctum, &me, keyed("k1", "one")).await;
        assert_eq!(why(again), once(Class::Uncertain, "answer_lost"));
    }
    // A handler that dropped what it was given, and never ran, is the same.
    let admitted = sanctum.gate().admit::<Note>(&me, keyed("k2", "one")).await;
    drop(admitted.unwrap());
    let again = notes.note(&sanctum, &me, keyed("k2", "one")).await;
    assert_eq!(why(again).0, Class::Uncertain);
    assert_eq!(notes.all().len(), 1);
}

#[tokio::test]
async fn a_call_its_owner_refused_is_refused_so_again() {
    let (sanctum, notes) = (home(AllowGate::default()), Notes::default());
    let me = testing::person(people().seated[0]);
    let no = Refusal::new(Class::Conflict, Reason::new("full"), "Full.");
    let refuses = no.clone();
    let refused = |_: Admitted<Note>| -> Answer { Box::pin(async { Err(refuses) }) };
    let first = sanctum
        .gate()
        .answer::<Note>(&me, keyed("k1", "one"), refused, notes.again());
    assert_eq!(first.await.map(drop).unwrap_err().refusal(), &no);
    let again = notes.note(&sanctum, &me, keyed("k1", "one")).await;
    assert_eq!(again.map(drop).unwrap_err().refusal(), &no);
    assert!(notes.all().is_empty());
}

#[tokio::test]
async fn a_key_is_its_callers_alone() {
    let (sanctum, notes) = (home(AllowGate::default()), Notes::default());
    let [me, other, _] = people().seated;
    for (who, answer) in [(me, "1"), (other, "2"), (me, "1"), (other, "2")] {
        // The very same call, down to its key.
        let caller = testing::person(who);
        let answered = notes.note(&sanctum, &caller, keyed("k1", "one")).await;
        assert_eq!(answered.unwrap().get(), answer);
    }
    let one = "one".to_owned();
    assert_eq!(notes.all(), [(me, one.clone()), (other, one)]);
    // Nor does one learn from it that the other's was another call.
    let third = testing::person(people().seated[2]);
    let theirs = notes.note(&sanctum, &third, keyed("k1", "two")).await;
    assert_eq!(theirs.unwrap().get(), "3");
}

#[tokio::test]
async fn a_key_holds_only_what_is_made_once() {
    let (sanctum, notes) = (home(AllowGate::default()), Notes::default());
    let (gate, me) = (sanctum.gate(), testing::person(people().seated[0]));
    let call = || keyed("k1", "one");
    // Asked again as often as anyone likes: each is made.
    for number in ["1", "2"] {
        let made = gate.answer::<Safe>(&me, call(), notes.first(), unrepeatable);
        assert_eq!(made.await.unwrap().get(), number);
    }
    // Never asked again: a repeat is told so, and nothing is made.
    let made = || gate.answer::<Never>(&me, keyed("k2", "one"), notes.first(), unrepeatable);
    assert_eq!(made().await.unwrap().get(), "3");
    assert_eq!(why(made().await), once(Class::Conflict, "already_answered"));
    // Without a key every call is another.
    for number in ["4", "5"] {
        let made = notes.note(&sanctum, &me, text("one")).await;
        assert_eq!(made.unwrap().get(), number);
    }
}

fn nth(number: u64) -> Generation {
    Generation::new(number).unwrap()
}

/// A caller that says it is an execution at this fence, for this person.
type Claim = fn(PersonId, Generation) -> Caller;

const RUN: Claim = |person, attempt| {
    let run = RunId::mint(1, [1; 10]);
    Caller::Run(RunClaim::new(run, attempt, person, None))
};
const TURN: Claim = |person, fence| {
    let turn = TurnId::mint(1, [1; 10]);
    Caller::Turn(TurnClaim::new(turn, fence, person, None))
};

/// A home where `fences` says which executions are open.
fn fenced(fences: &Fences, decisions: &Decisions) -> Sanctum {
    let gate = AllowGate {
        decisions: decisions.clone(),
        ..AllowGate::default()
    };
    gate.sanctum(Parts {
        catalog: Catalog::default().with::<Note>(),
        fences: Arc::new(fences.clone()),
        ..Parts::default()
    })
}

fn is_stale<T>(refused: Result<T, Refusal>) -> bool {
    let why = refused.map(drop).unwrap_err();
    assert_eq!(why.reason.as_str(), "execution_superseded");
    (why.class, why.stage) == (Class::Stale, Stage::Who)
}

#[tokio::test]
async fn an_execution_is_believed_only_by_its_owners_rows() {
    let [me, other, _] = people().seated;
    for (claim, another) in [(RUN, TURN), (TURN, RUN)] {
        let (fences, decisions) = (Fences::default(), Decisions::default());
        let (sanctum, notes) = (fenced(&fences, &decisions), Notes::default());
        let refused = async |caller: Caller| {
            let refused = notes.note(&sanctum, &caller, text("one")).await;
            let why = refused.map(drop).unwrap_err().refusal().clone();
            assert!(is_stale::<()>(Err(why)));
            // It is written down as any other refusal is.
            let written = decisions.written();
            assert_eq!(written.last().unwrap().ended, Some(Err(Class::Stale)));
        };
        // Nothing is open, whatever a caller says of itself.
        refused(claim(me, nth(2))).await;

        let open = claim(me, nth(2)).execution().unwrap();
        fences.open(me, open);
        let called = claim(me, nth(2));
        let call = sanctum.gate().admit::<Note>(&called, text("one")).await;
        assert_eq!(call.unwrap().execution(), Some(open));
        // One that was taken over, and one there has never been.
        refused(claim(me, Generation::FIRST)).await;
        refused(claim(me, nth(3))).await;
        // Another person's, by its very id and fence.
        refused(claim(other, nth(2))).await;
        // And one of the other kind.
        refused(another(me, nth(2))).await;
        // A run that ended is nobody's any more.
        fences.end(me, open);
        refused(claim(me, nth(2))).await;
        assert!(notes.all().is_empty());
    }
    assert_eq!(testing::person(me).execution(), None);
}

#[tokio::test]
async fn an_execution_that_was_taken_over_commits_nothing_more() {
    let me = people().seated[0];
    for claim in [RUN, TURN] {
        for ends in [false, true] {
            let fences = Fences::default();
            let sanctum = fenced(&fences, &Decisions::default());
            let caller = claim(me, nth(2));
            let open = caller.execution().unwrap();
            fences.open(me, open);
            let call = sanctum.gate().admit::<Note>(&caller, text("one")).await;
            let call = Arc::new(call.unwrap());
            let entered = |seat: bool| {
                let call = call.clone();
                sanctum.store().write(Lane::Normal, move |tx| {
                    if seat {
                        return call.seat(tx, people().thread).map(drop);
                    }
                    call.enter(tx).map(drop)
                })
            };
            assert_eq!(entered(false).await, Ok(()));
            assert_eq!(entered(true).await, Ok(()));
            // Between two of its transactions its place is taken.
            if ends {
                fences.end(me, open);
            } else {
                fences.open(me, claim(me, nth(3)).execution().unwrap());
            }
            assert!(is_stale(entered(false).await));
            assert!(is_stale(entered(true).await));
        }
    }
}

#[tokio::test]
async fn what_a_step_did_is_not_answered_to_a_later_one_that_is_not_open() {
    let me = people().seated[0];
    let fences = Fences::default();
    let sanctum = fenced(&fences, &Decisions::default());
    let notes = Notes::default();
    let (second, third) = (TURN(me, nth(2)), TURN(me, nth(3)));
    fences.open(me, second.execution().unwrap());
    let made = notes.note(&sanctum, &second, keyed("k1", "one")).await;
    assert_eq!(made.unwrap().get(), "1");
    fences.open(me, third.execution().unwrap());
    // The step that took over finds what was done. The one before it finds
    // nothing.
    let found = notes.note(&sanctum, &third, keyed("k1", "one")).await;
    assert_eq!(found.unwrap().get(), "1");
    let gone = notes.note(&sanctum, &second, keyed("k1", "one")).await;
    assert_eq!(why(gone).0, Class::Stale);
    assert_eq!(notes.all().len(), 1);
}

async fn cards(sanctum: &Sanctum, caller: &Caller) -> Result<Arc<Grant<SystemCards>>, Refusal> {
    let subject = RawSubject(to_raw_value(&json!({})).unwrap().into());
    let grant = sanctum.gate().open::<SystemCards>(caller, subject).await;
    grant.map(Arc::new)
}

/// What `grant` reads, in a transaction of its own.
async fn scope(sanctum: &Sanctum, grant: &Arc<Grant<SystemCards>>) -> Result<ScopeId, Refusal> {
    let grant = grant.clone();
    let read = sanctum
        .store()
        .read(move |tx| Ok::<_, Refusal>(grant.read(tx)?.scope()));
    read.await
}

/// A stream that has nothing to say yet.
struct Quiet;

impl<T: 'static> Items<T> for Quiet {
    fn next(&mut self) -> BoxFuture<'_, Option<T>> {
        Box::pin(std::future::pending())
    }
}

/// `grant`'s subscription, as a surface carries it, which has nothing to say
/// for a long time.
fn carried(grant: &Grant<SystemCards>) -> Subscription {
    Subscription::new(
        SystemCards::DECL,
        Source::<Event<Arc<RawValue>>>::new(Quiet),
        grant.ends().clone(),
    )
}

/// Whether `open` ends now.
async fn has_ended(open: &mut Subscription) -> bool {
    tokio::select! {
        biased;
        item = open.items.next() => item.is_none(),
        () = async {} => false,
    }
}

#[tokio::test]
async fn signing_out_ends_what_that_session_opened_and_nothing_else() {
    let [me, other, _] = people().seated;
    let sanctum = home(AllowGate::default());
    let (phone, sign_out) = testing::signed_in(me);
    let (laptop, _keep) = testing::signed_in(me);
    let (theirs, _keep_theirs) = testing::signed_in(other);
    let phone = Caller::from(phone);
    let on_phone = cards(&sanctum, &phone).await.unwrap();
    let kept = [
        cards(&sanctum, &laptop.into()).await.unwrap(),
        cards(&sanctum, &theirs.into()).await.unwrap(),
        // A paired chat has no session to end.
        cards(
            &sanctum,
            &testing::channel(StandingId::mint(1, [1; 10]), me),
        )
        .await
        .unwrap(),
    ];
    let call = sanctum.gate().admit::<Note>(&phone, text("one")).await;
    let call = call.unwrap();
    let mut ending = carried(&on_phone);
    assert!(!has_ended(&mut ending).await);
    assert!(scope(&sanctum, &on_phone).await.is_ok());

    // Whoever waits for its next item is woken and told.
    let waits = tokio::spawn(async move { ending.items.next().await.is_none() });
    tokio::task::yield_now().await;
    assert!(!waits.is_finished());
    sign_out.cancel();
    tokio::task::yield_now().await;
    assert!(waits.is_finished() && waits.await.unwrap());
    assert!(on_phone.revoked().is_cancelled());
    let refused = scope(&sanctum, &on_phone).await.unwrap_err();
    assert_eq!(refused.class, Class::Unauthenticated);
    // Nothing is opened or done in it any more, nor what was under way.
    let reopened = cards(&sanctum, &phone).await.map(drop).unwrap_err();
    assert_eq!(reopened.class, Class::Unauthenticated);
    let called = sanctum.gate().admit::<Note>(&phone, text("one")).await;
    assert_eq!(
        called.map(drop).unwrap_err().class(),
        Class::Unauthenticated
    );
    let commits = sanctum
        .store()
        .write(Lane::Normal, move |tx| call.enter(tx).map(drop));
    assert_eq!(commits.await.unwrap_err().class, Class::Unauthenticated);

    for (grant, whose) in kept.iter().zip([me, other, me]) {
        assert!(!grant.revoked().is_cancelled());
        assert!(!has_ended(&mut carried(grant)).await);
        let own = ScopeId::Athanor(testing::athanor_of(whose));
        assert_eq!(scope(&sanctum, grant).await, Ok(own));
    }
}

#[tokio::test]
async fn a_session_ends_at_its_time() {
    let me = people().seated[0];
    let parts = Parts::default();
    let clock = parts.clock.clone();
    let sanctum = AllowGate::default().sanctum(parts);
    let (caller, _keep) = testing::signed_in(me);
    let expires_at = caller.session().unwrap().expires_at();
    let caller = Caller::from(caller);
    let grant = cards(&sanctum, &caller).await.unwrap();
    let chat = testing::channel(StandingId::mint(1, [1; 10]), me);
    let chat = cards(&sanctum, &chat).await.unwrap();
    // Whoever carries it on knows when to stop.
    assert_eq!(grant.ends().at, Some(expires_at));
    assert_eq!(chat.ends().at, None);

    clock.advance_ms(testing::SESSION_MS - 1);
    assert!(scope(&sanctum, &grant).await.is_ok());
    clock.advance_ms(1);
    let refused = scope(&sanctum, &grant).await.unwrap_err();
    assert_eq!(refused.class, Class::Unauthenticated);
    let reopened = cards(&sanctum, &caller).await.map(drop).unwrap_err();
    assert_eq!(reopened.class, Class::Unauthenticated);
    assert!(scope(&sanctum, &chat).await.is_ok());
}

#[tokio::test]
async fn a_seat_is_good_while_its_session_goes_on() {
    let me = people().seated[0];
    let sanctum = home(AllowGate::default());
    let (caller, sign_out) = testing::signed_in(me);
    let caller = Caller::from(caller);
    let call = sanctum.gate().admit::<Note>(&caller, text("one")).await;
    let call = Arc::new(call.unwrap());
    let seat = |thread: SharedThreadId| {
        let call = call.clone();
        let store = sanctum.store();
        store.read(move |tx| call.seat(tx, thread).map(drop))
    };
    assert_eq!(seat(people().thread).await, Ok(()));
    sign_out.cancel();
    let refused = seat(people().thread).await.unwrap_err();
    assert_eq!(refused.class, Class::Unauthenticated);
}

#[tokio::test]
async fn a_signature_is_used_only_while_the_right_stands() {
    let signatures = Signatures::default();
    let sanctum = home(AllowGate {
        signatures: Some(signatures.clone()),
        ..AllowGate::default()
    });
    let gate = sanctum.gate();
    let (caller, sign_out) = testing::signed_in(people().seated[0]);
    let caller = Caller::from(caller);
    let change = |card| RawCall {
        confirmation: card,
        ..super::raw(super::put("One"))
    };
    let card = super::asked(gate.admit::<VaultPut>(&caller, change(None)).await);
    assert!(signatures.sign(card));
    let signed = async |caller: &Caller| {
        let call = gate.admit::<VaultPut>(caller, change(Some(card))).await;
        call.unwrap()
    };
    let uses = async |call: Admitted<VaultPut>| {
        let store = sanctum.store();
        let used = store.write(Lane::Normal, move |tx| {
            call.consume_confirmation(tx).map(drop)
        });
        used.await.map_err(|why| why.class)
    };
    let here = signed(&caller).await;
    sign_out.cancel();
    assert_eq!(uses(here).await, Err(Class::Unauthenticated));
    // It was not used up by that: signed in again, its person makes the
    // change they signed for.
    let again = testing::person(people().seated[0]);
    assert_eq!(uses(signed(&again).await).await, Ok(()));
    assert_eq!(uses(signed(&again).await).await, Err(Class::Conflict));
}

/// A stream whose next item is there only after `meanwhile` has happened,
/// in the very poll that finds it.
struct Meanwhile<F>(Option<F>);

fn item(seq: u64) -> Event<Arc<RawValue>> {
    let data = to_raw_value(&json!({ "seq": seq })).unwrap().into();
    Event {
        seq: prima::Seq(seq),
        data,
    }
}

impl<F: FnOnce() + Send + 'static> Items<Event<Arc<RawValue>>> for Meanwhile<F> {
    fn next(&mut self) -> BoxFuture<'_, Option<Event<Arc<RawValue>>>> {
        let meanwhile = self.0.take();
        Box::pin(async move {
            // On its way, and not there yet.
            tokio::task::yield_now().await;
            meanwhile.map(|meanwhile| {
                meanwhile();
                item(1)
            })
        })
    }
}

#[tokio::test]
async fn an_item_that_was_on_its_way_as_the_right_ended_is_not_sent() {
    let me = people().seated[0];
    let (parts, rights) = (Parts::default(), Rights::default());
    let clock = parts.clock.clone();
    let gate = AllowGate {
        rights: rights.clone(),
        ..AllowGate::default()
    };
    let sanctum = gate.sanctum(parts);
    let sent = async |caller: &Caller, meanwhile: Box<dyn FnOnce() + Send>| {
        let grant = cards(&sanctum, caller).await.unwrap();
        let items = Source::new(Meanwhile(Some(meanwhile)));
        let mut open = Subscription::new(SystemCards::DECL, items, grant.ends().clone());
        open.items.next().await
    };
    let (caller, sign_out) = testing::signed_in(me);
    let caller = Caller::from(caller);
    assert_eq!(sent(&caller, Box::new(|| ())).await.unwrap().seq.0, 1);
    let signs_out = Box::new(move || sign_out.cancel());
    assert!(sent(&caller, signs_out).await.is_none());

    // The session's own end, and the right's.
    let caller = testing::person(me);
    let expires = Box::new(move || clock.advance_ms(testing::SESSION_MS));
    assert!(sent(&caller, expires).await.is_none());
    let chat = testing::channel(StandingId::mint(1, [1; 10]), me);
    assert!(sent(&chat, Box::new(|| ())).await.is_some());
    let denies = Box::new(move || rights.deny(me));
    assert!(sent(&chat, denies).await.is_none());
}

#[tokio::test]
async fn what_is_left_to_send_when_a_session_ends_is_not_sent() {
    let parts = Parts::default();
    let clock = parts.clock.clone();
    let sanctum = AllowGate::default().sanctum(parts);
    let me = testing::person(people().seated[0]);
    let grant = cards(&sanctum, &me).await.unwrap();
    let items = Source::new(testing::Listed((1..=3).map(item).collect()));
    let mut open = Subscription::new(SystemCards::DECL, items, grant.ends().clone());
    assert!(open.items.next().await.is_some());
    clock.advance_ms(testing::SESSION_MS - 1);
    assert!(open.items.next().await.is_some());
    clock.advance_ms(1);
    assert!(open.items.next().await.is_none());
}

/// A test's gate has a definition be given what it names, and hands out leave
/// for a server's requests and a session's environment as a home's does, each
/// bound to what it is for.
#[tokio::test]
async fn a_gate_that_lets_everyone_in_gives_a_definition_its_credentials() {
    use prima::EntryId;
    use prima::dest::Method;
    use prima::digest::Digest;
    use prima::placement::Placement;
    use prima::teller::SessionOwner;
    use sanctum::Reader;
    use sanctum::cards::{Defined, Definition, EntryField, Program, ToolServer};
    use sanctum::ops::ChannelPair;
    use sanctum::testing::Admittance;

    let me = people().seated[0];
    let args = serde_json::from_value(super::pair()).unwrap();
    let admitted = AllowGate::admit::<ChannelPair>(&testing::person(me), &args).await;
    let Admittance { sanctum, call } = admitted;
    let line = Digest::of(b"a request");
    let server = ToolServer {
        name: "docs".to_owned(),
        definition: Digest::of(b"docs"),
        url: "https://mcp.example/mcp".to_owned(),
        entry: EntryId::mint(1, [3; 10]),
        placement: Placement::declared("authorization: Bearer {}"),
    };
    let held = |n: u8, field: &str| EntryField {
        variable: field.to_uppercase(),
        entry: EntryId::mint(1, [n; 10]),
        named: Some(field.to_owned()),
    };
    let program = Program {
        name: "coder".to_owned(),
        server: "srv_1".to_owned(),
        definition: Digest::of(b"coder"),
        environment: vec![held(5, "token"), held(4, "api_key")],
        keys: Vec::new(),
    };
    let to = SessionOwner {
        athanor: testing::athanor_of(me),
        server: "srv_1".to_owned(),
        generation: 1,
        epoch: 1,
        boot: "boot".to_owned(),
    };
    let (cards, session, attached) = (sanctum.cards(), to.clone(), server.entry);
    let given = sanctum.store().write(Lane::Normal, move |tx| {
        let grant = call.enter(tx)?;
        for definition in [
            Definition::ToolServer(server.clone()),
            Definition::Program(program.clone()),
        ] {
            let signed = call.consume_confirmation(tx)?;
            cards.define(tx, &call, signed, &definition)?;
        }
        let request = cards.tool_server(tx, &grant, &server, Method::Post, line)?;
        let shown = cards.program_session(tx, &grant, &program, &session)?;
        cards.undefine(tx, &grant, Defined::ToolServer("docs"))?;
        cards.undefine(tx, &grant, Defined::Program("srv_1"))?;
        // Who administers the home is the one of `people()` who does.
        assert!(!call.administers(tx)?);
        Ok::<_, Refusal>((request, shown))
    });
    let (request, shown) = given.await.unwrap();
    assert_eq!(request.line(), line);
    let reader = || Reader::Session(to.clone());
    assert_eq!(testing::lets(request, reader()), (Some(attached), None));
    let shown: Vec<_> = shown
        .into_iter()
        .map(|leave| testing::lets(leave, reader()))
        .collect();
    let expected = [(5, "token"), (4, "api_key")].map(|(n, field)| {
        let shown = (EntryId::mint(1, [n; 10]), 1, field.to_owned());
        (None, Some(shown))
    });
    assert_eq!(shown, expected);

    let caller = testing::person(people().administrator);
    let args = serde_json::from_value(super::pair()).unwrap();
    let admitted = AllowGate::admit::<ChannelPair>(&caller, &args).await;
    let call = admitted.call;
    let asked = admitted.sanctum.store();
    let asked = asked.read(move |tx| call.administers(tx));
    assert_eq!(asked.await, Ok(true));
}
