// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a call by name comes to, through the mailbox and back.

use aqua::ops::{
    MessageHandlers, MessageSend, ThreadEvents, ThreadHandlers, ThreadStop, ThreadStopAnswer,
};
use aqua::testkit::{ScriptedThreads, daily};
use prima::Catalog;
use sanctum::testing::{AllowGate, Parts, people, person, signed_in};
use serde_json::json;
use serde_json::value::to_raw_value;

use super::*;

impl Roster {
    /// The names of the operations it answers and of the streams it opens.
    pub(crate) fn names(&self) -> (Vec<String>, Vec<String>) {
        let Table {
            operations,
            streams,
            ..
        } = &self.table;
        let operations = operations.keys().map(OpName::to_string).collect();
        (
            operations,
            streams.keys().map(StreamName::to_string).collect(),
        )
    }
}

/// Starts each piece of work on the test's own runtime.
struct Spawned;

impl Tasks for Spawned {
    fn effect(&self, _name: &'static str, work: BoxFuture<'static, ()>) {
        tokio::spawn(work);
    }

    fn computes(&self, _name: &'static str, work: prima::task::Computing) {
        work();
    }

    fn run(&self, _name: &'static str, _work: prima::task::Work) {
        unreachable!("the roster starts nothing that stays")
    }
}

fn raw(value: serde_json::Value) -> Arc<serde_json::value::RawValue> {
    to_raw_value(&value).unwrap().into()
}

fn named(name: &str) -> OpName {
    OpName::parse(name).unwrap()
}

/// A Sanctum whose calls go through a mailbox to scripted threads, and
/// what stops the roster behind it.
fn home() -> (Arc<Sanctum>, prima::task::Canceller) {
    let (sending, receiving) = mailbox();
    let parts = Parts {
        catalog: aqua::ops::declare(Catalog::default()),
        handlers: Arc::new(sending),
        ..Parts::default()
    };
    let sanctum = Arc::new(AllowGate::default().sanctum(parts));
    let threads = ScriptedThreads::new(&sanctum).replies("Hello.");
    let mut table = Table::new(sanctum.gate().clone());
    let (sends, sent) = (threads.clone(), threads.clone());
    table.keyed::<MessageSend>(
        move |call| {
            let threads = sends.clone();
            Box::pin(async move { threads.send(call).await })
        },
        move |call| {
            let threads = sent.clone();
            Box::pin(async move { threads.send_repeat(call).await })
        },
    );
    // An operation that calls another by name before it answers.
    let gate = sanctum.gate().clone();
    table.keyed::<ThreadStop>(
        move |call| {
            let (gate, me) = (gate.clone(), person(call.person()));
            Box::pin(async move {
                let body = RawCall::new(raw(json!({ "body": "Stop" })));
                let sent = gate.dispatch(&me, named("message.send"), body).await;
                sent.map_err(|why| why.refusal().clone())?;
                Ok(ThreadStopAnswer::Idle {})
            })
        },
        |_| Box::pin(async { Ok(ThreadStopAnswer::Idle {}) }),
    );
    table.stream::<ThreadEvents>(move |grant, after| {
        let threads = threads.clone();
        Box::pin(async move { threads.events(grant, after).await })
    });
    let (canceller, token) = Token::new();
    tokio::spawn(Roster { receiving, table }.run(Arc::new(Spawned), token));
    (sanctum, canceller)
}

#[tokio::test]
async fn a_call_by_name_is_admitted_answered_and_written() {
    let (sanctum, _canceller) = home();
    let me = person(people().seated[0]);
    let call = RawCall::new(raw(json!({ "body": "Hi" })));
    let answer = sanctum
        .gate()
        .dispatch(&me, named("message.send"), call)
        .await
        .unwrap();
    let answer: serde_json::Value = serde_json::from_str(answer.get()).unwrap();
    assert_eq!(answer["sent"]["seq"], 1);

    let thread = json!({ "thread": daily(people().seated[0]) });
    let events = StreamName::parse("thread.events").unwrap();
    let subject = RawSubject(raw(thread.clone()));
    let mut opened = sanctum
        .gate()
        .subscribe(&me, events, subject, None)
        .await
        .unwrap();
    let first = opened.items.next().await.unwrap();
    let second = opened.items.next().await.unwrap();
    assert!(
        first.data.get().contains(r#""body":"Hi""#),
        "{}",
        first.data.get()
    );
    assert!(
        second.data.get().contains(r#""aqua":"#),
        "{}",
        second.data.get()
    );
    assert!(opened.items.next().await.is_none());

    // One that calls another through the same mailbox is answered.
    let stop = sanctum
        .gate()
        .dispatch(&me, named("thread.stop"), RawCall::new(raw(thread)));
    assert_eq!(stop.await.unwrap().get(), r#"{"idle":{}}"#);
}

#[tokio::test]
async fn a_call_by_name_made_again_is_answered_what_it_was() {
    let (sanctum, _canceller) = home();
    let [me, other, _] = people().seated;
    let said = async |who, body: &str| {
        let call = RawCall {
            idem: Some("k1".to_owned()),
            ..RawCall::new(raw(json!({ "body": body })))
        };
        let send = named("message.send");
        sanctum.gate().dispatch(&person(who), send, call).await
    };
    let mine = said(me, "Hi").await.unwrap();
    let theirs = said(other, "Hi").await.unwrap();
    assert_ne!(mine.get(), theirs.get());
    assert_eq!(said(me, "Hi").await.unwrap().get(), mine.get());
    assert_eq!(said(other, "Hi").await.unwrap().get(), theirs.get());
    let changed = said(me, "Ho").await.map(drop).unwrap_err();
    assert_eq!(changed.class(), Class::Conflict);
}

#[tokio::test]
async fn a_stream_opened_by_name_ends_with_its_session() {
    let (sanctum, _canceller) = home();
    let me = people().seated[0];
    let hi = RawCall::new(raw(json!({ "body": "Hi" })));
    let (here, sign_out) = signed_in(me);
    let (there, _keep) = signed_in(me);
    let (here, there) = (Caller::from(here), Caller::from(there));
    let send = named("message.send");
    assert!(sanctum.gate().dispatch(&here, send, hi).await.is_ok());
    let open = async |caller: &Caller| {
        let events = StreamName::parse("thread.events").unwrap();
        let subject = RawSubject(raw(json!({ "thread": daily(me) })));
        let opened = sanctum.gate().subscribe(caller, events, subject, None);
        opened.await.unwrap()
    };
    let (mut ended, mut kept) = (open(&here).await, open(&there).await);
    assert!(ended.items.next().await.is_some());
    assert_eq!(ended.ends.at, kept.ends.at);
    assert!(ended.ends.at.is_some());
    sign_out.cancel();
    // There is another item, and it is not sent.
    assert!(ended.ends.revoked.is_cancelled());
    assert!(ended.items.next().await.is_none());
    assert!(kept.items.next().await.is_some());
    assert!(kept.items.next().await.is_some());
}

#[tokio::test]
async fn what_is_wrong_is_refused_where_it_is_wrong() {
    let (sanctum, _canceller) = home();
    let me = person(people().seated[0]);
    let refused = async |name: &str, args: serde_json::Value| {
        let raw = RawCall::new(raw(args));
        let why = sanctum
            .gate()
            .dispatch(&me, named(name), raw)
            .await
            .map(drop)
            .unwrap_err();
        (why.class(), why.stage())
    };
    let unknown = refused("message.gone", json!({})).await;
    assert_eq!(unknown, (Class::NotFound, Stage::Known));
    let misshapen = refused("message.send", json!({ "body": "" })).await;
    assert_eq!(misshapen, (Class::InvalidArgument, Stage::Shaped));
}

#[tokio::test]
async fn a_closed_home_says_so() {
    let (sanctum, canceller) = home();
    canceller.cancel();
    let me = person(people().seated[0]);
    // The roster stops at its next turn. A call after it finds nobody.
    let last = loop {
        let raw = RawCall::new(raw(json!({ "body": "Hi" })));
        match sanctum
            .gate()
            .dispatch(&me, named("message.send"), raw)
            .await
        {
            Ok(_) => tokio::task::yield_now().await,
            Err(why) => break why,
        }
    };
    assert!(
        matches!(last.class(), Class::Unavailable | Class::Uncertain),
        "{last:?}"
    );
}
