// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A surface over a scripted roster: every name it calls is answered with
//! no domain behind it.

use std::sync::Arc;

use emissary::testkit::ScriptedRoster;
use prima::{OpName, Seq, Stream, StreamName};
use sanctum::ops::SystemCards;
use sanctum::testing::{AllowGate, Parts, people, person};
use sanctum::{RawCall, RawSubject};
use serde_json::json;
use serde_json::value::to_raw_value;

#[tokio::test]
async fn a_scripted_roster_answers_by_name() {
    let roster = Arc::new(
        ScriptedRoster::default()
            .answers("message.send", Ok(json!({ "sent": {} })))
            .streams(
                SystemCards::DECL,
                vec![json!({ "card": 1 }), json!({ "card": 2 })],
            ),
    );
    let sanctum = AllowGate::default().sanctum(Parts {
        handlers: roster.clone(),
        ..Parts::default()
    });
    let (gate, me) = (sanctum.gate(), person(people().seated[0]));
    let raw = |value: serde_json::Value| Arc::from(to_raw_value(&value).unwrap());

    let send = OpName::parse("message.send").unwrap();
    let answer = gate
        .dispatch(
            &me,
            send.clone(),
            RawCall::new(raw(json!({ "body": "Hi" }))),
        )
        .await;
    assert_eq!(answer.unwrap().get(), r#"{"sent":{}}"#);
    let gone = OpName::parse("message.gone").unwrap();
    assert!(
        gate.dispatch(&me, gone, RawCall::new(raw(json!({}))))
            .await
            .is_err()
    );
    assert_eq!(roster.called()[0], (send, r#"{"body":"Hi"}"#.to_owned()));

    let cards = StreamName::parse("system.cards").unwrap();
    let subject = RawSubject(raw(json!({})));
    let mut opened = gate
        .subscribe(&me, cards, subject, Some(Seq(1)))
        .await
        .unwrap();
    assert_eq!(opened.decl.lane, prima::op::Lane::System);
    let event = opened.items.next().await.unwrap();
    assert_eq!((event.seq, event.data.get()), (Seq(2), r#"{"card":2}"#));
    assert!(opened.items.next().await.is_none());
}
