// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Aqua as another crate sees it.

use std::sync::Arc;

use aqua::ops::thread::{Author, PostedMessage, ThreadEvent};
use aqua::ops::{MessageHandlers, MessageSend, MessageSendAnswer, ThreadEvents, ThreadHandlers};
use aqua::testkit::{ScriptedThreads, daily};
use arca::{EitherRead, ScopedRead};
use prima::{Catalog, Class, PersonId, Refusal, ScopeId, Seq, SharedThreadId, Stage, ThreadRef};
use sanctum::testing::{self, AllowGate, Parts, Rights, athanor_of, people, person};
use sanctum::{Grant, RawCall, RawSubject, Sanctum};
use serde_json::json;
use serde_json::value::to_raw_value;

/// A home whose Gate knows Aqua's operations and streams.
fn home(gate: AllowGate) -> Sanctum {
    gate.sanctum(Parts {
        catalog: aqua::ops::declare(Catalog::default()),
        ..Parts::default()
    })
}

async fn send(threads: &ScriptedThreads, key: &str, args: serde_json::Value) -> MessageSendAnswer {
    let sanctum = home(AllowGate::default());
    let raw = RawCall {
        idem: Some(key.to_owned()),
        ..RawCall::new(to_raw_value(&args).unwrap().into())
    };
    let me = person(people().seated[0]);
    let call = sanctum.gate().admit::<MessageSend>(&me, raw).await.unwrap();
    threads.send(call).await.unwrap()
}

/// `person`'s subscription to `thread`.
async fn subscribed(
    sanctum: &Sanctum,
    person: PersonId,
    thread: ThreadRef,
) -> Result<Grant<ThreadEvents>, Refusal> {
    let subject = RawSubject(to_raw_value(&json!({ "thread": thread })).unwrap().into());
    let caller = testing::person(person);
    sanctum.gate().open::<ThreadEvents>(&caller, subject).await
}

async fn events(threads: &ScriptedThreads, thread: ThreadRef, after: u64) -> Vec<(u64, String)> {
    let sanctum = home(AllowGate::default());
    let grant = subscribed(&sanctum, people().seated[0], thread)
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

/// The scope `grant` reads, in a transaction of its home.
async fn scope(
    sanctum: &Sanctum,
    grant: &Arc<Grant<ThreadEvents>>,
) -> Result<(ScopeId, Option<PersonId>), Refusal> {
    let grant = grant.clone();
    let read = sanctum.store().read(move |tx| {
        let rows = grant.read(tx)?;
        let seat = match &rows {
            EitherRead::Athanor(_) => None,
            EitherRead::Shared(rows) => Some(rows.person()),
        };
        Ok::<_, Refusal>((rows.scope(), seat))
    });
    read.await
}

#[tokio::test]
async fn a_subscription_is_to_the_thread_its_subject_names() {
    let people = people();
    let [me, other, third] = people.seated;
    let rights = Rights::default();
    let sanctum = home(AllowGate {
        rights: rights.clone(),
        ..AllowGate::default()
    });
    let own = ThreadRef::Own(daily(me));
    let (shared, pair) = (
        ThreadRef::Shared(people.thread),
        ThreadRef::Shared(people.pair),
    );
    let open = async |who, thread| Arc::new(subscribed(&sanctum, who, thread).await.unwrap());

    let mine = open(me, own).await;
    assert_eq!(
        scope(&sanctum, &mine).await,
        Ok((ScopeId::Athanor(athanor_of(me)), None))
    );
    let ours = open(me, shared).await;
    let in_thread = Ok((ScopeId::Shared(people.thread), Some(me)));
    assert_eq!(scope(&sanctum, &ours).await, in_thread);

    // A thread that is not theirs is as one that never was, before anything
    // of it is opened.
    let nowhere = ThreadRef::Shared(SharedThreadId::mint(1, [9; 10]));
    for (who, thread) in [(third, pair), (people.administrator, shared), (me, nowhere)] {
        let why = subscribed(&sanctum, who, thread)
            .await
            .map(drop)
            .unwrap_err();
        assert_eq!((why.class, why.stage), (Class::NotFound, Stage::Where));
    }

    // Leaving one thread ends what is read of it, and nothing else.
    let theirs = open(other, shared).await;
    let paired = open(me, pair).await;
    rights.unseat(me, people.thread);
    assert!(ours.revoked().is_cancelled());
    assert!(scope(&sanctum, &ours).await.is_err());
    for kept in [&mine, &theirs, &paired] {
        assert!(!kept.revoked().is_cancelled());
        assert!(scope(&sanctum, kept).await.is_ok());
    }
    // Added again, they subscribe again: what ended stays ended.
    rights.seat_again(me, people.thread);
    assert!(scope(&sanctum, &ours).await.is_err());
    assert_eq!(scope(&sanctum, &open(me, shared).await).await, in_thread);
    // No longer let in, they read nothing, not even their own.
    rights.deny(me);
    for ended in [&mine, &paired] {
        assert!(ended.revoked().is_cancelled());
        assert!(scope(&sanctum, ended).await.is_err());
    }
}
