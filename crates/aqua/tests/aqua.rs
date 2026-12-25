// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Aqua as another crate sees it.

use aqua::ops::thread::{Author, PostedMessage, ThreadEvent};
use aqua::ops::{MessageHandlers, MessageSend, MessageSendAnswer, ThreadEvents, ThreadHandlers};
use aqua::testkit::{ScriptedThreads, daily};
use prima::{Seq, ThreadRef};
use sanctum::testing::{AllowGate, Parts, people, person};
use sanctum::{RawCall, RawSubject};
use serde_json::json;
use serde_json::value::to_raw_value;

async fn send(threads: &ScriptedThreads, key: &str, args: serde_json::Value) -> MessageSendAnswer {
    let sanctum = AllowGate::default().sanctum(Parts::default());
    let raw = RawCall {
        idem: Some(key.to_owned()),
        ..RawCall::new(to_raw_value(&args).unwrap().into())
    };
    let me = person(people().seated[0]);
    let call = sanctum.gate().admit::<MessageSend>(&me, raw).await.unwrap();
    threads.send(call).await.unwrap()
}

async fn events(threads: &ScriptedThreads, thread: ThreadRef, after: u64) -> Vec<(u64, String)> {
    let sanctum = AllowGate::default().sanctum(Parts::default());
    let subject = RawSubject(to_raw_value(&json!({ "thread": thread })).unwrap().into());
    let me = person(people().seated[0]);
    let grant = sanctum
        .gate()
        .open::<ThreadEvents>(&me, subject)
        .await
        .unwrap();
    let mut items = threads.events(grant, Some(Seq(after))).await.unwrap();
    let mut read = Vec::new();
    while let Some(event) = items.next().await {
        let ThreadEvent::Message(PostedMessage { author, body, .. }) = event.data else {
            panic!("only messages are scripted")
        };
        let who = if matches!(author, Author::Aqua(_)) {
            "aqua"
        } else {
            "person"
        };
        read.push((event.seq.0, format!("{who}: {body}")));
    }
    read
}

#[tokio::test]
async fn a_message_without_a_thread_goes_to_the_daily_one_and_is_answered() {
    let threads = ScriptedThreads::default().replies("Hello.");
    let own = ThreadRef::Own(daily(people().seated[0]));
    let first = send(&threads, "k1", json!({ "body": "Hi" })).await;
    let MessageSendAnswer::Sent { thread, seq, .. } = &first;
    assert_eq!((*thread, *seq), (own, 1));
    // The same call again is the same message.
    assert_eq!(send(&threads, "k1", json!({ "body": "Hi" })).await, first);
    let said = [(1, "person: Hi".to_owned()), (2, "aqua: Hello.".to_owned())];
    assert_eq!(events(&threads, own, 0).await, said);
    assert_eq!(events(&threads, own, 1).await, said[1..]);
}

#[tokio::test]
async fn nobodys_aqua_answers_in_a_shared_thread() {
    let threads = ScriptedThreads::default().replies("Hello.");
    let shared = ThreadRef::Shared(people().thread);
    send(&threads, "k1", json!({ "thread": shared, "body": "Hi" })).await;
    assert_eq!(
        events(&threads, shared, 0).await,
        [(1, "person: Hi".to_owned())]
    );
}
