// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Memory's family, held to its catalog file at the Gate: every generated
//! example is read or refused as it says, for a caller on every plane its
//! operation is offered on; and every operation is let through or refused
//! for every kind of caller as `contracts/authority.json` and its own
//! declaration say.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

use aqua_memory::ops::{MemoryForget, MemoryList, MemoryRecall};
use arca::AthanorRead;
use prima::op::{CallerClass, Effect, ScopeClass, TurnApproval};
use prima::testkit::contracts_json;
use prima::{
    Catalog, Class, GateRejection, Generation, Ingress, Operation, PersonId, Plane, Refusal, RunId,
    Stage, TurnId,
};
use sanctum::Sanctum;
use sanctum::authority::{CallerKind, StandingKind, tables};
use sanctum::testing::{AllowGate, Directory, LiveGate, Parts, alice, people, person};
use sanctum::{Caller, Execution, ExecutionFences, RawCall, RunClaim, SignInAnswer, TurnClaim};
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::Value;
use serde_json::value::{RawValue, to_raw_value};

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

fn held(name: &str, case: &Value, read: Result<(), GateRejection>) {
    let why = &case["why"];
    match (case["expect"].as_str().unwrap(), read) {
        ("accepted", Ok(())) => {}
        // Read, and refused its place: nobody of a test's home sits in the
        // shared thread an example names.
        ("accepted", Err(no)) if (no.class(), no.stage()) == (Class::NotFound, Stage::Where) => {}
        ("refused", Err(no)) => {
            let met = (no.class(), no.stage());
            let shaped = (Class::InvalidArgument, Stage::Shaped);
            assert_eq!(met, shaped, "{name}: {why}");
        }
        (expected, read) => panic!("{name}: {why}: expected {expected}, got {read:?}"),
    }
}

/// What each kind of caller is told.
fn expected(kind: CallerKind, planes: &[Plane], class: CallerClass) -> Option<(Class, Stage)> {
    let plane = tables().plane(kind).unwrap();
    if !planes.contains(&plane) {
        Some((Class::NotFound, Stage::Known))
    } else if tables().admits(kind, class) {
        None
    } else if kind == CallerKind::Anonymous {
        Some((Class::Unauthenticated, Stage::Who))
    } else {
        Some((Class::Forbidden, Stage::Who))
    }
}

/// Every run and every turn is under way.
struct UnderWay;

impl ExecutionFences for UnderWay {
    fn holds(&self, _: &AthanorRead<'_, '_>, _: Execution) -> Result<bool, Refusal> {
        Ok(true)
    }
}

/// A run and a turn of `somebody`.
fn working(somebody: PersonId) -> [Caller; 2] {
    let (run, turn) = (RunId::mint(1, [1; 10]), TurnId::mint(1, [1; 10]));
    let first = Generation::FIRST;
    [
        Caller::Run(RunClaim::new(run, first, somebody, None)),
        Caller::Turn(TurnClaim::new(turn, first, somebody, None)),
    ]
}

fn parts() -> Parts {
    Parts {
        catalog: aqua_memory::ops::declare(Catalog::default()),
        fences: Arc::new(UnderWay),
        directory: Arc::new(Directory::holding(&[&alice()])),
        ..Parts::default()
    }
}

/// Two homes: one that lets everybody in, for what a call may say, and one
/// that decides by its own rows, for who may say it.
struct Homes {
    open: Sanctum,
    open_callers: Vec<Caller>,
    live: Sanctum,
    live_callers: Vec<(CallerKind, Caller)>,
    /// Each name, and how many examples were made of it.
    made: BTreeMap<String, usize>,
}

impl Homes {
    async fn new() -> Self {
        const ORIGIN: &str = "https://home.example";
        let somebody = people().seated[0];
        let [run, turn] = working(somebody);
        let open_callers = vec![person(somebody), run, turn];

        let sanctum = LiveGate.sanctum(parts());
        let people = sanctum.people();
        let asked = people.challenge(ORIGIN).await.unwrap();
        let answer = SignInAnswer {
            signed: alice().passkey_signs(&asked.request),
            origin: ORIGIN.to_owned(),
            ingress: Ingress::Loopback,
        };
        let session = people.sign_in(answer).await.unwrap();
        let me = people.session(&session.token, ORIGIN, Ingress::Loopback);
        let me: Caller = me.await.unwrap().into();
        let [run, turn] = working(me.person().unwrap());
        let live_callers = vec![
            (CallerKind::Anonymous, Caller::Anonymous(Ingress::Loopback)),
            (CallerKind::Session, me),
            (CallerKind::Run, run),
            (CallerKind::Turn, turn),
        ];
        Self {
            open: AllowGate::default().sanctum(parts()),
            open_callers,
            live: sanctum,
            live_callers,
            made: BTreeMap::new(),
        }
    }

    async fn operation<O: Operation<Answer: DeserializeOwned + Serialize>>(&mut self) {
        let (name, decl) = (O::NAME.to_string(), O::DECL);
        let file = contracts_json("generated/conformance/memory.json");
        let examples = &file["operations"][&name];
        let calls = examples["calls"].as_array().unwrap();
        let offered = self.open_callers.iter();
        for caller in offered.filter(|it| decl.planes.contains(&it.plane())) {
            for case in calls {
                let call = RawCall::new(raw(&case["args"]));
                let admitted = self.open.gate().admit::<O>(caller, call).await;
                held(&name, case, admitted.map(drop));
            }
        }
        for (case, sizes) in examples["answers"].as_object().unwrap() {
            for size in ["least", "most"] {
                let declared = spelled(&sizes[size]);
                let read: O::Answer = serde_json::from_value(declared.clone())
                    .unwrap_or_else(|why| panic!("{name}: {case} at its {size}: {why}"));
                assert_eq!(
                    serde_json::to_value(read).unwrap(),
                    declared,
                    "{name}: {case}"
                );
            }
        }
        for (kind, caller) in &self.live_callers {
            let call = RawCall::new(raw(&calls[0]["args"]));
            let admitted = self.live.gate().admit::<O>(caller, call).await;
            let refused = admitted.err().map(|why| (why.class(), why.stage()));
            let told = expected(*kind, decl.planes, decl.caller);
            assert_eq!(refused, told, "{name}: {kind:?}");
        }
        self.made.insert(name, calls.len());
    }
}

#[tokio::test]
async fn every_example_of_the_family_is_met_as_it_says_by_every_caller() {
    let mut homes = Homes::new().await;
    homes.operation::<MemoryForget>().await;
    homes.operation::<MemoryList>().await;
    homes.operation::<MemoryRecall>().await;
    // And there is no other.
    let file = contracts_json("generated/conformance/memory.json");
    assert_eq!(file["operations"].as_object().unwrap().len(), 3);
    assert!(
        file.get("streams")
            .is_none_or(|it| it == &serde_json::json!({}))
    );
    let catalog = aqua_memory::ops::declare(Catalog::default());
    assert_eq!(catalog.streams().count(), 0);
    let declared: BTreeSet<_> = catalog.operations().map(|it| it.name.to_string()).collect();
    assert_eq!(homes.made.into_keys().collect::<BTreeSet<_>>(), declared);
    assert_eq!(declared.len(), 3);
}

/// aqua.md §3.2: a turn recalls and does nothing else here, and asks its
/// person nothing for it. No chat and no run is offered any.
#[test]
fn a_turn_recalls_and_only_a_person_forgets() {
    let catalog = aqua_memory::ops::declare(Catalog::default());
    for decl in catalog.operations() {
        let name = decl.name.to_string();
        let recalls = name == "memory.recall";
        assert_eq!(decl.caller, CallerClass::Person, "{name}");
        assert!(decl.planes.contains(&Plane::External), "{name}");
        assert_eq!(decl.planes.contains(&Plane::Turn), recalls, "{name}");
        assert!(!decl.planes.contains(&Plane::Run), "{name}");
        let asks = recalls.then_some(TurnApproval::None);
        assert_eq!(decl.turn_approval, asks, "{name}");
        let effect = if name == "memory.forget" {
            Effect::Destructive
        } else {
            Effect::Read
        };
        assert_eq!(decl.effect, effect, "{name}");
        let scope = if recalls {
            ScopeClass::Athanor
        } else {
            ScopeClass::Thread
        };
        assert_eq!(decl.scope, scope, "{name}");
        assert!(!decl.kernel_only && !decl.requestable, "{name}");
        for standing in StandingKind::ALL {
            assert!(!tables().may_call(standing, decl), "{name}");
        }
    }
}
