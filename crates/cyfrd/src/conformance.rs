// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The generated examples, made as calls of the Gate: each is read or
//! refused as `contracts/generated/conformance/` says.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

use prima::testkit::contracts_json;
use prima::{Class, GateRejection, Operation, Stage, Stream};
use sanctum::testing::{AllowGate, Parts, people, person};
use sanctum::{Caller, RawCall, RawSubject, Sanctum};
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

/// Fails unless each case was read or refused as it expects.
fn held(name: &str, case: &Value, read: Result<(), GateRejection>) {
    let why = &case["why"];
    match (case["expect"].as_str().unwrap(), read) {
        ("accepted", Ok(())) => {}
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

/// Holds each operation and stream to its examples. The generated roster
/// calls it for every one there is.
pub(crate) struct Examples {
    sanctum: Sanctum,
    caller: Caller,
    /// Each name, and how many calls were made of it.
    made: BTreeMap<String, usize>,
}

impl Examples {
    pub(crate) async fn operation<O: Operation>(&mut self)
    where
        O::Answer: DeserializeOwned,
    {
        let name = O::NAME.to_string();
        let examples = examples(&name, "operations");
        let calls = examples["calls"].as_array().unwrap();
        for case in calls {
            let raw = RawCall::new(raw(&case["args"]));
            let admitted = self.sanctum.gate().admit::<O>(&self.caller, raw).await;
            held(&name, case, admitted.map(drop));
        }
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
        for case in subjects {
            let subject = RawSubject(raw(&case["args"]));
            let opened = self.sanctum.gate().open::<S>(&self.caller, subject).await;
            held(&name, case, opened.map(drop).map_err(GateRejection::from));
        }
        written::<S::Item>(&name, &examples["items"]);
        self.made.insert(name, subjects.len());
    }
}

#[tokio::test]
async fn every_example_is_read_or_refused_as_it_says() {
    let sanctum = AllowGate::default().sanctum(Parts {
        catalog: catalog(),
        ..Parts::default()
    });
    let mut held = Examples {
        sanctum,
        caller: person(people().seated[0]),
        made: BTreeMap::new(),
    };
    examples_of_all(&mut held).await;
    let (operations, streams) = names();
    let made: BTreeSet<_> = held.made.keys().cloned().collect();
    assert_eq!(made, operations.union(&streams).cloned().collect());
    assert!(
        held.made.values().all(|calls| *calls >= 4),
        "{:?}",
        held.made
    );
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
