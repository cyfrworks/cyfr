// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Compendium's four families, held to their catalog files at the Gate: every
//! generated example is read or refused as it says, for a caller on every
//! plane its operation is offered on; and every operation is let through or
//! refused for every kind of caller as `contracts/authority.json` and its
//! own declaration say.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

use arca::AthanorRead;
use compendium::ops::{
    BuildCompile, BuildToolchains, BuildValidate, EntryActivate, EntryDeactivate, EntryFork,
    EntryInspect, EntryPublish, EntryPull, EntryRemove, EntrySearch, RegistryAdd, RegistryDefaults,
    RegistryInspect, RegistryOffer, RegistrySearch, RegistrySet, SourceWrite,
};
use compendium::ports::Facts;
use prima::op::{CallerClass, Effect, Fresh, Reduces, ScopeClass, TurnApproval};
use prima::testkit::contracts_json;
use prima::{
    Catalog, Class, GateRejection, Generation, Ingress, OpDecl, Operation, PersonId, Plane,
    Refusal, RunId, Stage, TurnId,
};
use sanctum::authority::{CallerKind, StandingKind, tables};
use sanctum::testing::{AllowGate, Directory, LiveGate, Parts, alice, people, person, signs_in};
use sanctum::{Caller, Execution, ExecutionFences, RawCall, RunClaim, Sanctum, TurnClaim};
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::Value;
use serde_json::value::{RawValue, to_raw_value};

const FAMILIES: [&str; 4] = ["build", "entry", "registry", "source"];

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

/// The examples of the operation `name`, of its family's file.
fn examples(name: &str) -> &'static Value {
    let family = name.split_once('.').unwrap().0;
    let file = contracts_json(&format!("generated/conformance/{family}.json"));
    let found = &file["operations"][name];
    assert!(found.is_object(), "{name} has no examples");
    found
}

/// Fails unless each size of what is declared is read and written the same.
fn written<T: DeserializeOwned + Serialize>(name: &str, sizes: &Value) {
    for size in ["least", "most"] {
        let declared = spelled(&sizes[size]);
        let read: T = serde_json::from_value(declared.clone())
            .unwrap_or_else(|why| panic!("{name} at its {size}: {why}"));
        assert_eq!(serde_json::to_value(read).unwrap(), declared, "{name}");
    }
}

fn held(name: &str, case: &Value, read: Result<(), GateRejection>) {
    let why = &case["why"];
    match (case["expect"].as_str().unwrap(), read) {
        ("accepted", Ok(())) => {}
        ("refused", Err(no)) => {
            let met = (no.class(), no.stage());
            assert_eq!(
                met,
                (Class::InvalidArgument, Stage::Shaped),
                "{name}: {why}"
            );
        }
        (expected, read) => panic!("{name}: {why}: expected {expected}, got {read:?}"),
    }
}

/// What each kind of caller is told of an operation that reads.
fn expected(kind: CallerKind, decl: &OpDecl) -> Option<(Class, Stage)> {
    let (planes, class) = (decl.planes, decl.caller);
    let plane = tables().plane(kind).unwrap();
    if !planes.contains(&plane) {
        Some((Class::NotFound, Stage::Known))
    } else if tables().admits(kind, class) {
        // Whoever can sign is asked to: a turn's person is asked on a card of
        // the call's own instead.
        let signed = decl.fresh.is_some() && plane == Plane::External;
        signed.then_some((Class::ConfirmationRequired, Stage::Fresh))
    } else if kind == CallerKind::Anonymous {
        Some((Class::Unauthenticated, Stage::Who))
    } else {
        Some((Class::Forbidden, Stage::Who))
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
    let parts = Parts {
        catalog: compendium::ops::declare(Catalog::default()),
        entries: Arc::new(Facts),
        fences: Arc::new(UnderWay),
        directory: Arc::new(Directory::holding(&[&alice()])),
        ..Parts::default()
    };
    parts.with_domains(&[compendium::DOMAIN])
}

impl Homes {
    async fn new() -> Self {
        const ORIGIN: &str = "https://home.example";
        let somebody = people().seated[0];
        let [run, turn] = working(somebody);
        let open_callers = vec![person(somebody), run, turn];

        let sanctum = LiveGate.sanctum(parts());
        let session = signs_in(&sanctum, &alice(), ORIGIN).await.unwrap();
        let people = sanctum.people();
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
        let examples = examples(&name);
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
            written::<O::Answer>(&format!("{name}: {case}"), sizes);
        }
        for (kind, caller) in &self.live_callers {
            let call = RawCall::new(raw(&calls[0]["args"]));
            let admitted = self.live.gate().admit::<O>(caller, call).await;
            let refused = admitted.err().map(|why| (why.class(), why.stage()));
            assert_eq!(refused, expected(*kind, decl), "{name}: {kind:?}");
        }
        self.made.insert(name, calls.len());
    }
}

#[tokio::test]
async fn every_example_of_the_four_families_is_met_as_it_says_by_every_caller() {
    let mut homes = Homes::new().await;
    homes.operation::<EntryActivate>().await;
    homes.operation::<EntryDeactivate>().await;
    homes.operation::<EntryFork>().await;
    homes.operation::<EntryInspect>().await;
    homes.operation::<EntryPublish>().await;
    homes.operation::<EntryPull>().await;
    homes.operation::<EntryRemove>().await;
    homes.operation::<EntrySearch>().await;
    homes.operation::<BuildCompile>().await;
    homes.operation::<BuildToolchains>().await;
    homes.operation::<BuildValidate>().await;
    homes.operation::<SourceWrite>().await;
    homes.operation::<RegistryAdd>().await;
    homes.operation::<RegistryDefaults>().await;
    homes.operation::<RegistryInspect>().await;
    homes.operation::<RegistryOffer>().await;
    homes.operation::<RegistrySearch>().await;
    homes.operation::<RegistrySet>().await;

    // And there is no other.
    let catalog = compendium::ops::declare(Catalog::default());
    let declared = catalog
        .operations()
        .map(|decl| decl.name.to_string())
        .chain(catalog.streams().map(|decl| decl.name.to_string()));
    let declared: BTreeSet<String> = declared.collect();
    assert_eq!(
        homes.made.keys().cloned().collect::<BTreeSet<_>>(),
        declared
    );
    let examples = FAMILIES.map(|family| {
        let file = contracts_json(&format!("generated/conformance/{family}.json"));
        let named = |kind: &str| file[kind].as_object().map_or(0, serde_json::Map::len);
        named("operations") + named("streams")
    });
    assert_eq!(examples.iter().sum::<usize>(), declared.len());
}

/// contracts.md §4.6 and compendium.md §3.1, §5: how many there are, whose
/// they are, what a turn's person is asked about first, and what reaches out
/// of the home.
#[test]
fn the_four_families_keep_to_their_ceiling_and_to_what_a_turns_person_is_asked() {
    let catalog = compendium::ops::declare(Catalog::default());
    let operations: Vec<_> = catalog.operations().collect();
    assert_eq!(operations.len(), 18);
    let named = |picked: &dyn Fn(&OpDecl) -> bool| -> BTreeSet<String> {
        let picked = operations.iter().filter(|decl| picked(decl));
        picked.map(|decl| decl.name.to_string()).collect()
    };
    let these = |names: &[&str]| -> BTreeSet<String> {
        names.iter().map(|name| (*name).to_owned()).collect()
    };
    let written: Value = serde_json::from_str(sanctum::authority::WRITTEN).unwrap();
    let administered = written["administered"].as_array().unwrap();
    for decl in &operations {
        let name = decl.name.to_string();
        let family = name.split_once('.').unwrap().0;
        assert!(FAMILIES.contains(&family), "{name}");
        // What administers a home is offered where its administrator is.
        let at_home = administered
            .iter()
            .any(|held| held == &name || held == family);
        let homes = ["registry.defaults", "registry.offer"].contains(&&*name);
        assert_eq!(at_home, homes, "{name}");
        assert_eq!(decl.scope == ScopeClass::Home, at_home, "{name}");
        assert!(!decl.kernel_only, "{name}");
        // An address the home did not ask before is signed for, and so is
        // what is made public for good. Nothing else here is.
        let signed = match &*name {
            "registry.add" | "registry.offer" => Some(Fresh::RegistryChoice),
            "entry.publish" => Some(Fresh::Publication),
            _ => None,
        };
        assert_eq!(decl.fresh, signed, "{name}");
        // Each is a person's own call or their turn's: no chat calls one,
        // and no run is offered any.
        assert_eq!(decl.caller, CallerClass::Person, "{name}");
        for standing in StandingKind::ALL {
            assert!(!tables().may_call(standing, decl), "{name}");
        }
        assert!(!decl.planes.contains(&Plane::Run), "{name}");
        // Whether its person is asked is said of each a turn is offered, and
        // of no other.
        let of_a_turn = decl.planes.contains(&Plane::Turn);
        assert_eq!(decl.turn_approval.is_some(), of_a_turn, "{name}");
    }
    let asks = |how| move |decl: &OpDecl| decl.turn_approval == Some(how);
    assert_eq!(
        named(&asks(TurnApproval::Scoped)),
        these(&[
            "build.compile",
            "entry.activate",
            "entry.deactivate",
            "entry.fork",
            "entry.pull",
            "source.write",
        ])
    );
    assert_eq!(
        named(&asks(TurnApproval::OnceOnly)),
        these(&["entry.publish", "entry.remove"])
    );
    assert_eq!(
        named(&asks(TurnApproval::None)),
        these(&[
            "build.toolchains",
            "build.validate",
            "entry.inspect",
            "entry.search",
        ])
    );
    // Of all of these, switching an entry off alone only takes away.
    assert_eq!(
        named(&|decl| decl.reduces_authority != Reduces::No),
        these(&["entry.deactivate"])
    );
    assert_eq!(
        named(&|decl| decl.effect == Effect::External),
        these(&["entry.publish", "entry.pull"])
    );
}
