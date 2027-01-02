// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The generated examples, made as calls of the Gate: each is read or
//! refused as `contracts/generated/conformance/` says, for a caller on every
//! plane its operation is offered on and on no other.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

use arca::{Head, Lane};
use prima::op::{Reduces, Replay, ScopeClass};
use prima::testkit::contracts_json;
use prima::{
    Class, GateRejection, Generation, Ingress, Operation, PersonId, Plane, Refusal, RunId,
    SharedThreadId, Stage, Stream, TurnId,
};
use sanctum::testing::{
    self, AllowGate, Directory, Fences, LiveGate, Parts, alice, decisions, last_decision, people,
    person, signs_in,
};
use sanctum::{
    AUTHORITY_REDUCED, Admitted, Caller, RawCall, RawSubject, RunClaim, Sanctum, TurnClaim,
};
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::Value;
use serde_json::value::{RawValue, to_raw_value};

use crate::generated::roster::{FAMILIES, catalog, examples as examples_of_all};

/// `value` with each `{"$repeat": [what, times]}` written out.
fn spelled(value: &Value) -> Value {
    let Some([what, times]) = value["$repeat"].as_array().map(Vec::as_slice) else {
        return match value {
            Value::Array(items) => items.iter().map(spelled).collect(),
            Value::Object(members) => {
                let member = |(name, value): (&String, &Value)| (name.clone(), spelled(value));
                members.iter().map(member).collect()
            }
            _ => value.clone(),
        };
    };
    let times = usize::try_from(times.as_u64().unwrap()).unwrap();
    match what {
        Value::String(text) => text.repeat(times).into(),
        Value::Array(items) => vec![spelled(&items[0]); times].into(),
        _ => panic!("{what} is not repeated"),
    }
}

fn raw(value: &Value) -> Arc<RawValue> {
    to_raw_value(&spelled(value)).unwrap().into()
}

/// Every family's file of examples, by the generated roster's own list.
fn families() -> impl Iterator<Item = &'static Value> {
    let file = |family| contracts_json(&format!("{FOLDER}/{family}.json"));
    FAMILIES.into_iter().map(file)
}

const FOLDER: &str = "generated/conformance";

/// The names of every operation and of every stream that has examples.
pub(crate) fn names() -> (BTreeSet<String>, BTreeSet<String>) {
    let named = |kind: &str| {
        let kinds = families().filter_map(|file| file[kind].as_object());
        kinds.flat_map(|named| named.keys().cloned()).collect()
    };
    (named("operations"), named("streams"))
}

/// The examples of `name` in its family's file.
fn examples(name: &str, kind: &str) -> &'static Value {
    let file = families().find(|file| file[kind].get(name).is_some());
    &file.unwrap_or_else(|| panic!("{name} has no examples"))[kind][name]
}

/// Whether what `args` ask under `scope` reaches a shared thread by a seat: a
/// thread's scope does where they name a shared one.
fn seated(scope: ScopeClass, args: &Value) -> bool {
    match scope {
        ScopeClass::Shared => true,
        ScopeClass::Thread => {
            let thread = args["thread"].as_str();
            thread.is_some_and(|it| SharedThreadId::parse(it).is_ok())
        }
        ScopeClass::Athanor | ScopeClass::Home | ScopeClass::None => false,
    }
}

/// Fails unless each case was read or refused as it expects. `seated` is
/// whether what it is of reaches a shared thread by a seat.
fn held(name: &str, seated: bool, case: &Value, read: Result<(), GateRejection>) {
    let why = &case["why"];
    match (case["expect"].as_str().unwrap(), read) {
        ("accepted", Ok(())) => {}
        // Read, and refused its place: nobody of a test's home sits in the
        // shared thread an example names. Nothing else is refused a place
        // it was read for.
        ("accepted", Err(rejection))
            if seated
                && (rejection.class(), rejection.stage()) == (Class::NotFound, Stage::Where) => {}
        ("refused", Err(rejection)) => {
            let met = (rejection.class(), rejection.stage());
            assert_eq!(
                met,
                (Class::InvalidArgument, Stage::Shaped),
                "{name}: {why}"
            );
        }
        (expected, read) => panic!("{name}: {why}: expected {expected}, got {read:?}"),
    }
}

/// Fails unless what `sizes` declares, at its least and at its most, is
/// read as a `T` and written back the same.
fn written<T: DeserializeOwned + Serialize>(name: &str, sizes: &Value) {
    for size in ["least", "most"] {
        let declared = spelled(&sizes[size]);
        let read: T = serde_json::from_value(declared.clone())
            .unwrap_or_else(|why| panic!("{name} at its {size}: {why}"));
        assert_eq!(serde_json::to_value(read).unwrap(), declared, "{name}");
    }
}

/// `args`, of the thread that everybody of a test's home sits in where they are
/// of a shared one: nobody sits in the one an example names.
fn in_a_seat(args: &Value) -> Value {
    let mut args = args.clone();
    let thread = args["thread"].as_str();
    if thread.is_some_and(|it| SharedThreadId::parse(it).is_ok()) {
        args["thread"] = people().thread.to_string().into();
    }
    args
}

/// Holds each operation and stream to its examples. The generated roster
/// calls it for every one there is.
pub(crate) struct Examples {
    sanctum: Arc<Sanctum>,
    /// One on each plane.
    callers: Vec<Caller>,
    /// Each name, and how many calls were made of it.
    made: BTreeMap<String, usize>,
    /// Those that were counted among what takes authority away.
    reduced: BTreeSet<String>,
    /// A home that decides by its own rows, and somebody in it on each plane.
    live: Sanctum,
    live_callers: Vec<Caller>,
    /// How many of the rows that home wrote hold a key, and how many do not.
    rows: [usize; 2],
}

/// Somebody at home, an attempt of theirs and a step of theirs, and what says
/// that both are open.
fn callers() -> (Vec<Caller>, Fences) {
    let (somebody, fences) = (people().seated[0], Fences::default());
    (beside(person(somebody), somebody, &fences), fences)
}

/// `caller`, who is `somebody`, with an attempt of theirs and a step of theirs.
fn beside(caller: Caller, somebody: PersonId, fences: &Fences) -> Vec<Caller> {
    let (run, turn) = (RunId::mint(1, [1; 10]), TurnId::mint(1, [1; 10]));
    let first = Generation::FIRST;
    let callers = vec![
        caller,
        Caller::Run(RunClaim::new(run, first, somebody, None)),
        Caller::Turn(TurnClaim::new(turn, first, somebody, None)),
    ];
    for execution in callers.iter().filter_map(Caller::execution) {
        fences.open(somebody, execution);
    }
    callers
}

/// A home that decides by its own rows, with everything the catalog has, and
/// somebody who signed in to it on each plane.
async fn live() -> (Sanctum, Vec<Caller>) {
    const ORIGIN: &str = "https://home.example";
    let fences = Arc::new(Fences::default());
    let sanctum = LiveGate.sanctum(Parts {
        catalog: catalog(),
        fences: fences.clone(),
        directory: Arc::new(Directory::holding(&[&alice()])),
        ..Parts::default()
    });
    let session = signs_in(&sanctum, &alice(), ORIGIN).await.unwrap();
    let people = sanctum.people();
    let me = people.session(&session.token, ORIGIN, Ingress::Loopback);
    let me: Caller = me.await.unwrap().into();
    let mine = me.person().unwrap();
    (sanctum, beside(me, mine, &fences))
}

/// Those of `callers` that something offered on `planes` is offered to. An
/// operation of runs and turns is asked by no person.
fn offered<'a>(callers: &'a [Caller], planes: &[Plane]) -> Vec<&'a Caller> {
    let offered = callers.iter().filter(|it| planes.contains(&it.plane()));
    let offered: Vec<_> = offered.collect();
    assert_eq!(offered.len(), planes.len(), "{planes:?}");
    offered
}

impl Examples {
    /// Enters `call` in a transaction as its owner does, whichever crate that
    /// is: no owner writes in one it did not. One that is declared to take
    /// authority away is counted by that and by what changes there, with the
    /// record for the home's witness. No other is, and neither is one that
    /// finds nothing to take.
    async fn counts<O: Operation>(&mut self, mut call: Admitted<O>) {
        let store = self.sanctum.store();
        let records = store.signal(Head::of(AUTHORITY_REDUCED));
        let reduces = O::DECL.reduces_authority == Reduces::Yes;
        let name = O::NAME.to_string();
        for changes in [false, true] {
            let before = (store.mark().await.unwrap().authority_rev, *records.borrow());
            let sanctum = self.sanctum.clone();
            let entered = store.write(Lane::Control, move |tx| {
                drop(call.enter(tx)?);
                if changes {
                    testing::changes(&sanctum, tx)?;
                }
                Ok::<_, Refusal>(call)
            });
            call = entered.await.unwrap();
            let after = (store.mark().await.unwrap().authority_rev, *records.borrow());
            let by = u64::from(reduces && changes);
            assert_eq!(after, (before.0 + by, before.1 + by), "{name}");
        }
        if reduces {
            self.reduced.insert(name);
        }
    }

    /// Asks a home's own Gate for what reads and for what does not, each with a
    /// key and without one. Of what it was asked with the home's rows have the
    /// digest, where the call holds its key, and nothing of any other call.
    async fn is_written<O: Operation>(&mut self, calls: &[Value]) {
        let name = O::NAME.to_string();
        let before = last_decision(&self.live).await;
        let unread = calls.iter().find(|it| it["expect"] == "refused").unwrap();
        for caller in offered(&self.live_callers, O::DECL.planes) {
            for (nth, case) in [&calls[0], unread].into_iter().enumerate() {
                let key = format!("{name}-{nth}-{:?}", caller.plane());
                for idem in [None, Some(key)] {
                    // It is not about how often.
                    testing::unhurried(&self.live);
                    let call = RawCall {
                        idem,
                        ..RawCall::new(raw(&case["args"]))
                    };
                    drop(self.live.gate().admit::<O>(caller, call).await);
                }
            }
        }
        for row in decisions(&self.live, before).await {
            let holds = row.admitted && row.idem.is_some() && O::DECL.replay != Replay::Safe;
            assert_eq!(row.digest.is_some(), holds, "{name}: {row:?}");
            self.rows[usize::from(!holds)] += 1;
        }
    }

    pub(crate) async fn operation<O: Operation>(&mut self)
    where
        O::Answer: DeserializeOwned,
    {
        let name = O::NAME.to_string();
        let examples = examples(&name, "operations");
        let calls = examples["calls"].as_array().unwrap();
        let callers = self.callers.clone();
        for caller in offered(&callers, O::DECL.planes) {
            for case in calls {
                let args = if O::DECL.reduces_authority == Reduces::Yes {
                    in_a_seat(&case["args"])
                } else {
                    case["args"].clone()
                };
                let raw = RawCall::new(raw(&args));
                let admitted = self.sanctum.gate().admit::<O>(caller, raw).await;
                let seated = seated(O::DECL.scope, &case["args"]);
                let admitted = match admitted {
                    Ok(call) => {
                        self.counts(call).await;
                        Ok(())
                    }
                    Err(why) => Err(why),
                };
                held(&name, seated, case, admitted);
            }
        }
        self.is_written::<O>(calls).await;
        // What its owner answers is written as its declaration says.
        for (case, sizes) in examples["answers"].as_object().unwrap() {
            written::<O::Answer>(&format!("{name}: {case}"), sizes);
        }
        self.made.insert(name, calls.len());
    }

    pub(crate) async fn stream<S: Stream>(&mut self)
    where
        S::Item: DeserializeOwned,
    {
        let name = S::NAME.to_string();
        let examples = examples(&name, "streams");
        let subjects = examples["subjects"].as_array().unwrap();
        for caller in offered(&self.callers, S::DECL.planes) {
            for case in subjects {
                let subject = RawSubject(raw(&case["args"]));
                let opened = self.sanctum.gate().open::<S>(caller, subject).await;
                let seated = seated(S::DECL.scope, &case["args"]);
                let opened = opened.map(drop).map_err(GateRejection::from);
                held(&name, seated, case, opened);
            }
        }
        written::<S::Item>(&name, &examples["items"]);
        self.made.insert(name, subjects.len());
    }
}

#[tokio::test]
async fn every_example_is_read_or_refused_as_it_says() {
    let (callers, fences) = callers();
    let sanctum = AllowGate::default().sanctum(Parts {
        catalog: catalog(),
        fences: Arc::new(fences),
        ..Parts::default()
    });
    let (live, live_callers) = live().await;
    let mut held = Examples {
        sanctum: Arc::new(sanctum),
        callers,
        made: BTreeMap::new(),
        reduced: BTreeSet::new(),
        live,
        live_callers,
        rows: [0, 0],
    };
    examples_of_all(&mut held).await;
    let (operations, streams) = names();
    let made: BTreeSet<_> = held.made.keys().cloned().collect();
    assert_eq!(made, operations.union(&streams).cloned().collect());
    // Every operation that is declared to take authority away, whoever owns it.
    let declared = catalog();
    let declared = declared
        .operations()
        .filter(|it| it.reduces_authority == Reduces::Yes);
    let declared: BTreeSet<_> = declared.map(|it| it.name.to_string()).collect();
    assert_eq!(held.reduced, declared);
    assert!(declared.len() > 15, "{declared:?}");
    // Some of its calls held their keys, and most did not.
    assert!(held.rows[0] > 10 && held.rows[1] > 300, "{:?}", held.rows);
    assert!(
        held.made.values().all(|calls| *calls >= 4),
        "{:?}",
        held.made
    );
}

/// An Aqua that nobody changed answers by each program CYFR ships: what it is
/// offered, by all that is declared, is no more than any of them takes.
#[test]
fn what_an_aqua_is_offered_fits_every_program() {
    for beside in [false, true] {
        let tools = aqua::testkit::offered_to_programs(&catalog(), beside);
        assert!(tools.len() > 20, "{}", tools.len());
        assert_eq!(opus::testkit::programs::takes_not(&tools), [""; 0]);
    }
}

#[test]
fn what_runs_and_turns_alone_are_offered_is_asked_by_no_person() {
    let (callers, _) = callers();
    let planes = |planes: &[Plane]| -> Vec<Plane> {
        let offered = offered(&callers, planes);
        offered.into_iter().map(Caller::plane).collect()
    };
    let within = [Plane::Run, Plane::Turn];
    assert_eq!(planes(&within), within);
    assert_eq!(planes(&[Plane::External]), [Plane::External]);
}

/// A family's file that the roster has no fragment for is one nobody holds
/// anything to.
#[test]
fn every_file_of_examples_is_a_familys() {
    let folder = concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../contracts/generated/conformance"
    );
    let files = std::fs::read_dir(folder).unwrap().map(|entry| {
        let name = entry.unwrap().file_name().into_string().unwrap();
        name.strip_suffix(".json").unwrap().to_owned()
    });
    assert_eq!(
        files.collect::<BTreeSet<_>>(),
        FAMILIES.map(str::to_owned).into()
    );
}
