// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A turn under Sanctum's own rows: what becomes of it when the session or
//! the paired chat it was asked by, or its person's place in the home, ends.

#[path = "../../../sanctum/tests/home/account.rs"]
#[expect(dead_code, reason = "Sanctum's own tests do more with an account")]
mod account;

use std::sync::Arc;

use account::{Account, Directory, alice, bob};
use aqua::ops::MessageSendAnswer;
use opus::RunState;
use opus::testkit::Scripted;
use prima::chat::Platform;
use prima::secret::Secret;
use prima::task::{BoxFuture, Exit};
use prima::teller::{Answer, Envelope};
use prima::{Class, GateRejection, Ingress, StandingId, ThreadId, ThreadRef};
use sanctum::ops::{
    ChannelHandlers, ChannelPair, SystemCards, SystemHandlers, SystemSettle, VaultHandlers,
    VaultPut,
};
use sanctum::testing::{self, FakeCustody, LiveGate, Parts};
use sanctum::{Caller, Outcome, Pairing, RawCall, RawSubject, SessionToken, SignInAnswer};
use serde_json::value::to_raw_value;
use serde_json::{Value, json};

use super::turns::{Home, ended, home_of, lines, reads_a_page, says, until_it_waits, waiting};

const ORIGIN: &str = "https://home.example";
const BOT: &str = "ent_01a09fee-045b-770b-b745-a62792bb8799";

/// A home that decides by its own rows, and its teller.
fn live(runs: Scripted) -> (Home, FakeCustody) {
    let teller = FakeCustody::default();
    let parts = Parts {
        directory: Arc::new(Directory::holding(&[&alice(), &bob()])),
        custody: teller.custody(),
        ..Parts::default()
    };
    (
        home_of(runs, parts, |parts| LiveGate.sanctum(parts)),
        teller,
    )
}

async fn signs_in(home: &Home, account: &Account) -> (Caller, SessionToken) {
    let people = home.sanctum.people();
    let asked = people.challenge(ORIGIN).await.unwrap();
    let answer = SignInAnswer {
        signed: account.passkey_signs(&asked.request),
        origin: ORIGIN.to_owned(),
        ingress: Ingress::Loopback,
    };
    let token = people.sign_in(answer).await.unwrap().token;
    let caller = people.session(&token, ORIGIN, Ingress::Loopback).await;
    (caller.unwrap().into(), token)
}

fn raw(args: &Value) -> RawCall {
    RawCall::new(to_raw_value(args).unwrap().into())
}

/// `call` made again with the card it waits for, once Alice signed that.
async fn confirmed(
    home: &Home,
    me: &Caller,
    call: impl AsyncFn(RawCall) -> Outcome,
    args: Value,
) -> Value {
    let refused: GateRejection = call(raw(&args)).await.map(drop).unwrap_err();
    let card = refused.card().unwrap();
    let gate = home.sanctum.gate();
    let every = RawSubject(to_raw_value(&json!({})).unwrap().into());
    let cards = gate.open::<SystemCards>(me, every).await.unwrap();
    let cards = SystemHandlers::cards(&*home.sanctum, cards, None).await;
    let shown = cards.unwrap().next().await.unwrap().data;
    assert_eq!(shown.card, card);
    let signed = alice().passkey_signs(shown.signing.as_deref().unwrap());
    let verdict = json!({
        "card": card, "revision": shown.revision, "verdict": "sign", "signed": signed,
    });
    let settle = gate.admit::<SystemSettle>(me, raw(&verdict)).await;
    let settled = SystemHandlers::settle(&*home.sanctum, settle.unwrap()).await;
    settled.unwrap();
    let again = RawCall {
        confirmation: Some(card),
        ..raw(&args)
    };
    serde_json::from_str(call(again).await.unwrap().get()).unwrap()
}

/// A chat of `me`'s, paired as people pair one.
async fn chat(home: &Home, teller: &FakeCustody, me: &Caller) -> (StandingId, Caller) {
    let sanctum = &home.sanctum;
    let sealed = Answer::Sealed {
        envelope: Envelope("sealed".to_owned()),
    };
    let _ = teller.clone().answers(Ok(sealed));
    let bot = json!({
        "entry": BOT, "revision": 1, "name": "Bot", "kind": "chat", "disclosable": false,
        "destination": {
            "hosts": ["api.example.com"], "scheme": "https", "port": 443, "methods": ["POST"],
            "paths": []
        },
        "sealed": { "kid": "intake-1", "enc": "e".repeat(87), "ciphertext": "c".repeat(40) },
    });
    let put = async |raw| {
        let (owner, gate) = (sanctum.clone(), sanctum.gate());
        let first = move |call| Box::pin(async move { owner.put(call).await }) as _;
        gate.answer::<VaultPut>(me, raw, first, sanctum::unrepeatable)
            .await
    };
    confirmed(home, me, put, bot).await;
    let pair = async |raw| {
        let (owner, gate) = (sanctum.clone(), sanctum.gate());
        let first = move |call| Box::pin(async move { owner.pair(call).await }) as _;
        gate.answer::<ChannelPair>(me, raw, first, sanctum::unrepeatable)
            .await
    };
    let paired = confirmed(
        home,
        me,
        pair,
        json!({ "platform": "telegram", "bot": BOT }),
    )
    .await;
    let unpaired = &paired["unpaired"];
    let channel = serde_json::from_value(unpaired["channel"].clone()).unwrap();
    let channels = sanctum.channels();
    let redeemed = channels.redeem(Pairing {
        channel,
        platform: Platform::Telegram,
        chat: "chat-1",
        user: "user-1",
        code: Secret::new(unpaired["code"].as_str().unwrap().to_owned()),
    });
    (channel, redeemed.await.unwrap())
}

async fn say(home: &Home, caller: &Caller, body: &str) -> ThreadId {
    let sent = home.send(caller, body, json!({ "body": body })).await;
    let MessageSendAnswer::Sent { thread, .. } = sent.unwrap();
    let ThreadRef::Own(thread) = thread else {
        panic!("it is their own")
    };
    thread
}

async fn read(home: &Home, caller: &Caller, thread: ThreadId) -> Vec<(u64, String)> {
    waiting(&mut home.events(caller, thread, None).await.unwrap()).await
}

/// The brain of the first turn answers so, and that turn is carried on.
async fn answers(home: &Home, answer: &Value, carried: BoxFuture<'static, Exit>) {
    home.answers(0, answer).await;
    assert_eq!(carried.await, Exit::Done);
}

const ANSWERED: [(u64, &str); 3] = [(1, "person: Hi"), (3, "aqua: Hello."), (4, "Answered")];
const LEFT: [(u64, &str); 2] = [(1, "person: Hi"), (2, "Working")];

#[tokio::test]
async fn signing_out_ends_the_session_and_not_the_turn_asked_in_it() {
    let (home, _) = live(Scripted::default().then(Ok(RunState::Running)));
    let (me, token) = signs_in(&home, &alice()).await;
    let thread = say(&home, &me, "Hi").await;
    let mut carried = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut carried).await, None);
    let people = home.sanctum.people();
    people.sign_out(&token, ORIGIN).await.unwrap();
    let said = home.send(&me, "k2", json!({ "body": "Ho" })).await;
    assert_eq!(said.unwrap_err().class(), Class::Unauthenticated);
    answers(&home, &says("Hello."), carried).await;
    let (me, _) = signs_in(&home, &alice()).await;
    assert_eq!(read(&home, &me, thread).await, lines(ANSWERED));
}

#[tokio::test]
async fn a_person_the_home_let_go_has_no_turn_that_goes_on() {
    for stays in [true, false] {
        let script = Scripted::default()
            .then(Ok(RunState::Running))
            .then(Ok(RunState::Running));
        let (home, _) = live(script);
        let (me, _) = signs_in(&home, &alice()).await;
        say(&home, &me, "Hi").await;
        let mut carried = home.carried().unwrap();
        assert_eq!(until_it_waits(&mut carried).await, None);
        if !stays {
            testing::deny(&home.sanctum, me.person().unwrap()).await;
        }
        home.answers(0, &reads_a_page()).await;
        // Its brain asked for a page: who stays is got it.
        let expected = if stays { None } else { Some(Exit::Done) };
        assert_eq!(until_it_waits(&mut carried).await, expected);
        assert_eq!(home.runs.started().len(), if stays { 2 } else { 1 });
    }
}

#[tokio::test]
async fn a_turn_asked_by_a_chat_goes_on_only_while_the_chat_is_paired() {
    for paired in [true, false] {
        let (home, teller) = live(Scripted::default().then(Ok(RunState::Running)));
        let (me, token) = signs_in(&home, &alice()).await;
        let (channel, chat) = chat(&home, &teller, &me).await;
        let thread = say(&home, &chat, "Hi").await;
        let mut carried = home.carried().unwrap();
        assert_eq!(until_it_waits(&mut carried).await, None);
        if paired {
            // It never was the browser's.
            let people = home.sanctum.people();
            people.sign_out(&token, ORIGIN).await.unwrap();
        } else {
            testing::stop(&home.sanctum, channel, true).await;
        }
        answers(&home, &says("Hello."), carried).await;
        let (me, _) = signs_in(&home, &alice()).await;
        let expected = if paired { lines(ANSWERED) } else { lines(LEFT) };
        assert_eq!(read(&home, &me, thread).await, expected);
    }
}

#[tokio::test]
async fn the_next_turn_goes_by_whoever_asked_what_it_answers() {
    let script = Scripted::default()
        .then(Ok(RunState::Running))
        .then(ended(&says("Two.")));
    let (home, teller) = live(script);
    let (me, _) = signs_in(&home, &alice()).await;
    let (channel, chat) = chat(&home, &teller, &me).await;
    let thread = say(&home, &me, "Hi").await;
    let mut carried = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut carried).await, None);
    // Asked by the chat while the first goes on, which is not the chat's.
    say(&home, &chat, "Ho").await;
    testing::stop(&home.sanctum, channel, true).await;
    answers(&home, &says("Hello."), carried).await;
    home.carry().await;
    let expected = [
        (1, "person: Hi"),
        (3, "person: Ho"),
        (4, "aqua: Hello."),
        (5, "Answered"),
        (6, "Working"),
    ];
    assert_eq!(read(&home, &me, thread).await, lines(expected));
    assert_eq!(home.runs.started().len(), 1);
}
