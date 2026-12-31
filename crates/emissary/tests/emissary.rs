// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Emissary over connections in memory: what each route answers and to whom,
//! what a kernel's socket carries, what an open frame may ask, what goes
//! through a paired chat, and what one does by a token of its own.

#![expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]

#[path = "emissary/chat.rs"]
mod chat;
#[path = "emissary/chat_cards.rs"]
mod chat_cards;
#[path = "emissary/chat_outage.rs"]
mod chat_outage;
#[path = "emissary/chat_posted.rs"]
mod chat_posted;
#[path = "emissary/chat_socket.rs"]
mod chat_socket;
#[path = "emissary/conformance.rs"]
mod conformance;
#[path = "emissary/device.rs"]
mod device;
#[path = "emissary/doors.rs"]
mod doors;
#[path = "emissary/http.rs"]
mod http;
#[path = "emissary/strangers.rs"]
mod strangers;
#[path = "emissary/support.rs"]
mod support;
#[path = "emissary/sync.rs"]
mod sync;
#[path = "emissary/token.rs"]
mod token;
#[path = "emissary/tunnel.rs"]
mod tunnel;
#[path = "emissary/wire.rs"]
mod wire;

use std::sync::Arc;

use ::emissary::sync::Ret;
use ::emissary::testkit::ScriptedRoster;
use prima::{CardId, GateRejection, OpName, Seq, Stream, StreamName};
use sanctum::ops::SystemCards;
use sanctum::testing::{AllowGate, Parts, people, person};
use sanctum::{RawCall, RawSubject};
use serde_json::json;
use serde_json::value::to_raw_value;

/// A surface over a scripted roster: every name it calls is answered with no
/// domain behind it.
#[tokio::test]
async fn a_scripted_roster_answers_by_name() {
    let card = CardId::mint(1, [1; 10]);
    let roster = Arc::new(
        ScriptedRoster::default()
            .answers("message.send", Ok(json!({ "sent": {} })))
            .answers("vault.put", Err(GateRejection::confirm(card)))
            .streams(
                SystemCards::DECL,
                vec![json!({ "card": 1 }), json!({ "card": 2 })],
            ),
    );
    let sanctum = AllowGate::default().sanctum(Parts {
        catalog: roster.catalog(),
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
    // One nobody has never reaches the roster.
    assert_eq!(roster.called(), [(send, r#"{"body":"Hi"}"#.to_owned())]);

    // A card the Gate raised is what the kernel reads.
    let put = OpName::parse("vault.put").unwrap();
    let asked = gate.dispatch(&me, put, RawCall::new(raw(json!({})))).await;
    let ret = serde_json::to_value(Ret::of(3, asked)).unwrap();
    assert_eq!((&ret["t"], &ret["id"]), (&json!("ret"), &json!(3)));
    assert_eq!(ret["refusal"]["card"], json!(card));
    assert_eq!(ret.get("ok"), None);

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
