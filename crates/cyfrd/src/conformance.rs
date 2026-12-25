// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The generated examples, made as calls of the Gate: each is read or
//! refused as `contracts/generated/conformance/` says.

use std::sync::Arc;

use prima::testkit::contracts_json;
use prima::{Class, Operation, Refusal, Stage, Stream};
use sanctum::testing::{AllowGate, Parts, people, person};
use sanctum::{RawCall, RawSubject, Sanctum};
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

/// The examples of `name` in its family's file.
fn examples(name: &str, kind: &str) -> &'static Value {
    let family = name.split_once('.').unwrap().0;
    let file = contracts_json(&format!("generated/conformance/{family}.json"));
    let examples = &file[kind][name];
    assert!(examples.is_object(), "{name} has no examples");
    examples
}

/// Fails unless each case was read or refused as it expects.
fn held(name: &str, case: &Value, read: Result<(), Refusal>) {
    let why = &case["why"];
    match (case["expect"].as_str().unwrap(), read) {
        ("accepted", Ok(())) => {}
        ("refused", Err(refusal)) => {
            let met = (refusal.class, refusal.stage);
            assert_eq!(
                met,
                (Class::InvalidArgument, Stage::Shaped),
                "{name}: {why}"
            );
        }
        (expected, read) => panic!("{name}: {why}: expected {expected}, got {read:?}"),
    }
}

async fn operation<O: Operation>(sanctum: &Sanctum) -> usize {
    let me = person(people().seated[0]);
    let cases = examples(O::NAME.as_str(), "operations")["calls"]
        .as_array()
        .unwrap();
    for case in cases {
        let admitted = sanctum
            .gate()
            .admit::<O>(&me, RawCall::new(raw(&case["args"])))
            .await;
        held(O::NAME.as_str(), case, admitted.map(drop));
    }
    cases.len()
}

async fn stream<S: Stream>(sanctum: &Sanctum) -> usize {
    let me = person(people().seated[0]);
    let cases = examples(S::NAME.as_str(), "streams")["subjects"]
        .as_array()
        .unwrap();
    for case in cases {
        let opened = sanctum
            .gate()
            .open::<S>(&me, RawSubject(raw(&case["args"])))
            .await;
        held(S::NAME.as_str(), case, opened.map(drop));
    }
    cases.len()
}

#[tokio::test]
async fn every_example_is_read_or_refused_as_it_says() {
    let sanctum = AllowGate::default().sanctum(Parts::default());
    let made = [
        operation::<sanctum::ops::VaultIntake>(&sanctum).await,
        operation::<sanctum::ops::VaultPut>(&sanctum).await,
        operation::<sanctum::ops::ChannelPair>(&sanctum).await,
        operation::<sanctum::ops::SystemSettle>(&sanctum).await,
        operation::<compendium::ops::FrameOpen>(&sanctum).await,
        operation::<opus::ops::RunStart>(&sanctum).await,
        operation::<aqua::ops::MessageSend>(&sanctum).await,
        operation::<aqua::ops::ThreadStop>(&sanctum).await,
        stream::<sanctum::ops::SystemCards>(&sanctum).await,
        stream::<aqua::ops::ThreadEvents>(&sanctum).await,
    ];
    assert!(made.iter().all(|cases| *cases >= 3), "{made:?}");
}

/// What an owner answers is written as its declaration says, at its least
/// and at its most.
#[test]
fn every_answer_is_written_as_it_is_declared() {
    fn written<A: serde::de::DeserializeOwned + serde::Serialize>(name: &str) {
        for (case, sizes) in examples(name, "operations")["answers"].as_object().unwrap() {
            for size in ["least", "most"] {
                let declared = spelled(&sizes[size]);
                let read: A = serde_json::from_value(declared.clone())
                    .unwrap_or_else(|why| panic!("{name}: {case} at its {size}: {why}"));
                assert_eq!(
                    serde_json::to_value(read).unwrap(),
                    declared,
                    "{name}: {case}"
                );
            }
        }
    }
    written::<sanctum::ops::VaultIntakeAnswer>("vault.intake");
    written::<sanctum::ops::VaultPutAnswer>("vault.put");
    written::<sanctum::ops::ChannelPairAnswer>("channel.pair");
    written::<sanctum::ops::SystemSettleAnswer>("system.settle");
    written::<compendium::ops::FrameOpenAnswer>("frame.open");
    written::<opus::ops::RunStartAnswer>("run.start");
    written::<aqua::ops::MessageSendAnswer>("message.send");
    written::<aqua::ops::ThreadStopAnswer>("thread.stop");
}
