// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Aqua as another crate sees it.

#![expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]

#[path = "aqua/aloud.rs"]
mod aloud;
#[path = "aqua/answered.rs"]
mod answered;
#[path = "aqua/assistant.rs"]
mod assistant;
#[path = "aqua/canvas.rs"]
mod canvas;
#[path = "aqua/clock.rs"]
mod clock;
#[path = "aqua/conformance.rs"]
mod conformance;
#[path = "aqua/lists.rs"]
mod lists;
#[path = "aqua/live.rs"]
mod live;
#[path = "aqua/origins.rs"]
mod origins;
#[path = "aqua/pictures.rs"]
mod pictures;
#[path = "aqua/pressed.rs"]
mod pressed;
#[path = "aqua/program.rs"]
mod program;
#[path = "aqua/role.rs"]
mod role;
#[path = "aqua/seed.rs"]
mod seed;
#[path = "aqua/tiles.rs"]
mod tiles;
#[path = "aqua/timed.rs"]
mod timed;
#[path = "aqua/told.rs"]
mod told;
#[path = "aqua/turns.rs"]
mod turns;
#[path = "aqua/unreadable.rs"]
mod unreadable;
#[path = "aqua/waiting.rs"]
mod waiting;

use std::collections::BTreeSet;
use std::sync::Arc;

use aqua::ops::thread::{Author, PostedMessage, ThreadEvent};
use aqua::ops::{
    MessageHandlers, MessageSend, MessageSendAnswer, ThreadEvents, ThreadHandlers, ThreadStop,
};
use aqua::testkit::{ScriptedThreads, daily};
use arca::{EitherRead, ScopedRead};
use prima::{
    Catalog, Class, GateRejection, PersonId, Refusal, ScopeId, Seq, SharedThreadId, Stage,
    ThreadRef,
};
use sanctum::testing::{self, AllowGate, Parts, Rights, athanor_of, people, person};
use sanctum::{Caller, Grant, RawCall, RawSubject, Sanctum};
use serde_json::json;
use serde_json::value::to_raw_value;

/// A home whose Gate knows Aqua's operations and streams.
fn home(gate: AllowGate) -> Sanctum {
    gate.sanctum(Parts {
        catalog: aqua::ops::declare(Catalog::default()),
        ..Parts::default()
    })
}

/// `who` says it under `key`, as the roster has it answered.
async fn send(
    sanctum: &Sanctum,
    threads: &ScriptedThreads,
    (who, key): (PersonId, &str),
    args: serde_json::Value,
) -> Result<MessageSendAnswer, GateRejection> {
    send_as(sanctum, threads, (person(who), key), args).await
}

async fn send_as(
    sanctum: &Sanctum,
    threads: &ScriptedThreads,
    (caller, key): (Caller, &str),
    args: serde_json::Value,
) -> Result<MessageSendAnswer, GateRejection> {
    let raw = RawCall {
        idem: Some(key.to_owned()),
        ..RawCall::new(to_raw_value(&args).unwrap().into())
    };
    let (first, repeat) = (threads.clone(), threads.clone());
    let answer = sanctum.gate().answer::<MessageSend>(
        &caller,
        raw,
        |call| Box::pin(async move { first.send(call).await }),
        |call| Box::pin(async move { repeat.send_repeat(call).await }),
    );
    let answer = answer.await?;
    Ok(serde_json::from_str(answer.get()).unwrap())
}

/// `person`'s subscription to `thread`.
async fn subscribed(
    sanctum: &Sanctum,
    person: PersonId,
    thread: ThreadRef,
) -> Result<Grant<ThreadEvents>, Refusal> {
    opened(sanctum, &testing::person(person), thread).await
}

async fn opened(
    sanctum: &Sanctum,
    caller: &Caller,
    thread: ThreadRef,
) -> Result<Grant<ThreadEvents>, Refusal> {
    let subject = RawSubject(to_raw_value(&json!({ "thread": thread })).unwrap().into());
    sanctum.gate().open::<ThreadEvents>(caller, subject).await
}

/// What `who` is sent of `thread` from after `after`.
async fn events(
    sanctum: &Sanctum,
    threads: &ScriptedThreads,
    who: PersonId,
    (thread, after): (ThreadRef, u64),
) -> Vec<(u64, String)> {
    let grant = subscribed(sanctum, who, thread).await.unwrap();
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
    let sanctum = home(AllowGate::default());
    let threads = ScriptedThreads::new(&sanctum).replies("Hello.");
    let me = people().seated[0];
    let own = ThreadRef::Own(daily(me));
    let hi = async || send(&sanctum, &threads, (me, "k1"), json!({ "body": "Hi" })).await;
    let first = hi().await.unwrap();
    let MessageSendAnswer::Sent { thread, seq, .. } = &first;
    assert_eq!((*thread, *seq), (own, 1));
    // The same call again is the same message.
    assert_eq!(hi().await.unwrap(), first);
    let said = [(1, "person: Hi".to_owned()), (2, "aqua: Hello.".to_owned())];
    let read = async |after| events(&sanctum, &threads, me, (own, after)).await;
    assert_eq!(read(0).await, said);
    assert_eq!(read(1).await, said[1..]);
}

/// What is pointed at comes back with its message, and nobody points at
/// anything through a chat, as in a home of Aqua's own.
#[tokio::test]
async fn a_person_points_at_what_they_say_and_a_chat_at_nothing() {
    let sanctum = home(AllowGate::default());
    let threads = ScriptedThreads::new(&sanctum);
    let me = people().seated[0];
    let args = json!({ "body": "This", "pointing": { "revision": 3, "nodes": ["hut"] } });
    let chat = testing::channel(prima::StandingId::mint(1, [1; 10]), me);
    let refused = send_as(&sanctum, &threads, (chat, "k1"), args.clone()).await;
    let refused = refused.unwrap_err();
    assert_eq!(refused.refusal().reason.as_str(), "chat_points_at_nothing");
    send(&sanctum, &threads, (me, "k2"), args.clone())
        .await
        .unwrap();
    let grant = subscribed(&sanctum, me, own(me)).await.unwrap();
    let mut items = threads.events(grant, None).await.unwrap();
    let ThreadEvent::Message(said) = items.next().await.unwrap().data else {
        panic!("a message")
    };
    assert_eq!(json!(said.pointing), args["pointing"]);
    assert!(items.next().await.is_none());
}

#[tokio::test]
async fn nobodys_aqua_answers_in_a_shared_thread() {
    let sanctum = home(AllowGate::default());
    let threads = ScriptedThreads::new(&sanctum).replies("Hello.");
    let shared = ThreadRef::Shared(people().thread);
    let args = json!({ "thread": shared, "body": "Hi" });
    let [me, other, _] = people().seated;
    let sent = send(&sanctum, &threads, (me, "k1"), args).await;
    assert!(sent.is_ok());
    // Everyone who sits there reads the same.
    for who in [me, other] {
        let read = events(&sanctum, &threads, who, (shared, 0)).await;
        assert_eq!(read, [(1, "person: Hi".to_owned())]);
    }
}

#[tokio::test]
async fn two_people_who_say_the_same_under_one_key_each_said_it() {
    let sanctum = home(AllowGate::default());
    let threads = ScriptedThreads::new(&sanctum);
    let [me, other, _] = people().seated;
    let shared = ThreadRef::Shared(people().thread);
    let hi = async |who, args| send(&sanctum, &threads, (who, "k1"), args).await.unwrap();
    for (who, args) in [
        (me, json!({ "body": "Hi" })),
        (other, json!({ "body": "Hi" })),
    ] {
        let first = hi(who, args.clone()).await;
        let MessageSendAnswer::Sent { thread, .. } = &first;
        assert_eq!(*thread, ThreadRef::Own(daily(who)));
        assert_eq!(hi(who, args).await, first);
        assert_eq!(
            events(&sanctum, &threads, who, (own(who), 0)).await.len(),
            1
        );
    }

    // In one thread they share too, where each message is one of its own.
    let both = json!({ "thread": shared, "body": "Hi" });
    let say = async |who, key| {
        let sent = send(&sanctum, &threads, (who, key), both.clone()).await;
        let MessageSendAnswer::Sent { message, seq, .. } = sent.unwrap();
        (message.to_string(), seq)
    };
    let (mine, theirs) = (say(me, "k2").await, say(other, "k2").await);
    assert_eq!((mine.1, theirs.1), (1, 2));
    assert_eq!(say(me, "k2").await, mine);
    assert_eq!(say(other, "k2").await, theirs);
    let MessageSendAnswer::Sent { message, .. } = hi(me, json!({ "body": "Hi" })).await;
    // No two messages of any threads have one id.
    let ids = BTreeSet::from([mine.0, theirs.0, message.to_string()]);
    assert_eq!(ids.len(), 3);
    let read = events(&sanctum, &threads, me, (shared, 0)).await;
    assert_eq!(read.len(), 2);

    // Another message under a key that was used is refused, and not said.
    let changed = send(&sanctum, &threads, (me, "k1"), json!({ "body": "Ho" })).await;
    assert_eq!(changed.unwrap_err().class(), Class::Conflict);
    assert_eq!(events(&sanctum, &threads, me, (own(me), 0)).await.len(), 1);
}

/// Their Daily thread.
fn own(who: PersonId) -> ThreadRef {
    ThreadRef::Own(daily(who))
}

#[tokio::test]
async fn what_one_person_says_to_their_aqua_is_read_by_nobody_else() {
    let sanctum = home(AllowGate::default());
    let threads = ScriptedThreads::new(&sanctum).replies("Hello.");
    let [me, other, _] = people().seated;
    let mine = json!({ "thread": own(me), "body": "Between us" });
    let sent = send(&sanctum, &threads, (me, "k1"), mine.clone()).await;
    assert!(sent.is_ok());
    // By the very id of the thread: there is none of theirs.
    for who in [other, people().administrator] {
        let read = events(&sanctum, &threads, who, (own(me), 0)).await;
        assert_eq!(read, []);
    }
    // Nor does what they say to that id reach it.
    let theirs = json!({ "thread": own(me), "body": "Let me in" });
    let _ = send(&sanctum, &threads, (other, "k1"), theirs).await;
    let read = events(&sanctum, &threads, me, (own(me), 0)).await;
    let said = ["person: Between us", "aqua: Hello."].map(str::to_owned);
    assert_eq!(read, Vec::from_iter((1..).zip(said)));
}

/// `caller` says it under `key`, and `meanwhile` happens after the Gate let
/// the call through and before Aqua has it, whether it is the first or a
/// repeat.
async fn overtaken(
    sanctum: &Sanctum,
    threads: &ScriptedThreads,
    (caller, key): (&Caller, &str),
    args: serde_json::Value,
    meanwhile: impl Fn(),
) -> Class {
    let raw = RawCall {
        idem: Some(key.to_owned()),
        ..RawCall::new(to_raw_value(&args).unwrap().into())
    };
    let (first, repeat) = (threads.clone(), threads.clone());
    let answer = sanctum.gate().answer::<MessageSend>(
        caller,
        raw,
        |call| {
            meanwhile();
            Box::pin(async move { first.send(call).await })
        },
        |call| {
            meanwhile();
            Box::pin(async move { repeat.send_repeat(call).await })
        },
    );
    answer.await.map(drop).unwrap_err().class()
}

#[tokio::test]
async fn aqua_neither_acts_nor_answers_once_its_caller_signed_out() {
    let me = people().seated[0];
    let sanctum = home(AllowGate::default());
    let threads = ScriptedThreads::new(&sanctum);
    for thread in [own(me), ThreadRef::Shared(people().thread)] {
        let say = json!({ "thread": thread, "body": "Hi" });
        let said = async || {
            let read = events(&sanctum, &threads, me, (thread, 0)).await;
            read.len()
        };
        let (unsaid, asked) = (format!("{thread}/1"), format!("{thread}/2"));

        // Before it is said.
        let (caller, sign_out) = testing::signed_in(me);
        let caller = Caller::from(caller);
        let signs_out = || sign_out.cancel();
        let call = (&caller, &*unsaid);
        let class = overtaken(&sanctum, &threads, call, say.clone(), signs_out).await;
        assert_eq!(class, Class::Unauthenticated);
        assert_eq!(said().await, 0);

        // It was said, and is asked for again.
        let first = send(&sanctum, &threads, (me, &asked), say.clone()).await;
        let (caller, sign_out) = testing::signed_in(me);
        let caller = Caller::from(caller);
        let signs_out = || sign_out.cancel();
        let call = (&caller, &*asked);
        let class = overtaken(&sanctum, &threads, call, say.clone(), signs_out).await;
        assert_eq!(class, Class::Unauthenticated);
        assert_eq!(said().await, 1);
        // Signed in again, they are told.
        let again = send(&sanctum, &threads, (me, &asked), say).await;
        assert_eq!(again.unwrap(), first.unwrap());
        assert_eq!(said().await, 1);
    }

    // Nor does it stop what goes on, or read a thread out.
    let (caller, sign_out) = testing::signed_in(me);
    let caller = Caller::from(caller);
    let stop = json!({ "thread": daily(me) });
    let stop = RawCall::new(to_raw_value(&stop).unwrap().into());
    let stop = sanctum.gate().admit::<ThreadStop>(&caller, stop).await;
    let grant = opened(&sanctum, &caller, own(me)).await.unwrap();
    sign_out.cancel();
    let stopped = threads.stop(stop.unwrap()).await;
    assert_eq!(stopped.unwrap_err().class, Class::Unauthenticated);
    let read = threads.events(grant, None).await.map(drop);
    assert_eq!(read.unwrap_err().class, Class::Unauthenticated);
}

#[tokio::test]
async fn aqua_neither_acts_nor_answers_where_its_caller_sits_no_more() {
    let me = people().seated[0];
    let rights = Rights::default();
    let sanctum = home(AllowGate {
        rights: rights.clone(),
        ..AllowGate::default()
    });
    let threads = ScriptedThreads::new(&sanctum);
    let thread = people().thread;
    let shared = ThreadRef::Shared(thread);
    let say = json!({ "thread": shared, "body": "Hi" });
    let first = send(&sanctum, &threads, (me, "k1"), say.clone()).await;
    assert!(first.is_ok());
    let caller = person(me);
    for key in ["k1", "k2"] {
        let leaves = || {
            rights.unseat(me, thread);
        };
        let class = overtaken(&sanctum, &threads, (&caller, key), say.clone(), leaves).await;
        assert_eq!(class, Class::NotFound);
        rights.seat_again(me, thread);
        let read = events(&sanctum, &threads, me, (shared, 0)).await;
        assert_eq!(read.len(), 1);
    }
}

#[tokio::test]
async fn signing_out_ends_the_threads_that_session_followed() {
    let me = people().seated[0];
    let sanctum = home(AllowGate::default());
    let (phone, sign_out) = testing::signed_in(me);
    let (laptop, _keep) = testing::signed_in(me);
    let (phone, laptop) = (Caller::from(phone), Caller::from(laptop));
    let of = async |caller: &Caller, thread| {
        let grant = opened(&sanctum, caller, thread).await;
        grant.map(Arc::new)
    };
    let threads = [
        ThreadRef::Own(daily(me)),
        ThreadRef::Shared(people().thread),
    ];
    let (mut here, mut there) = (Vec::new(), Vec::new());
    for thread in threads {
        here.push(of(&phone, thread).await.unwrap());
        there.push(of(&laptop, thread).await.unwrap());
    }
    for grant in here.iter().chain(&there) {
        assert!(scope(&sanctum, grant).await.is_ok());
    }
    sign_out.cancel();
    for (grant, thread) in here.iter().zip(threads) {
        assert!(grant.revoked().is_cancelled());
        let refused = scope(&sanctum, grant).await.unwrap_err();
        assert_eq!(refused.class, Class::Unauthenticated);
        assert!(of(&phone, thread).await.is_err());
    }
    for grant in &there {
        assert!(!grant.revoked().is_cancelled());
        assert!(scope(&sanctum, grant).await.is_ok());
    }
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
