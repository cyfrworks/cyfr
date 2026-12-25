// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Sanctum as another crate sees it.

use std::sync::Arc;

use arca::{Lane, ScopedRead};
use prima::dest::{Destination, HostPattern, Method, Scheme};
use prima::digest::Digest;
use prima::task::Tasks;
use prima::teller::{
    Answer, IntakeKey, Job, Placement, RequestHead, SendLimits, TellerRefusal, Template, VERSION,
};
use prima::{
    Actor, Class, Generation, HomeId, OpName, Plane, Refusal, ScopeId, Stage, StandingId, ThreadRef,
};
use sanctum::cards::{Allowed, Checked, Confirmed, Line, LineKind};
use sanctum::ops::{ChannelPair, ChannelPairArgs, SystemCards, VaultPut};
use sanctum::testing::{
    self, AllowGate, FakeCustody, Inline, LineAnswer, Parts, RefuseGate, people,
};
use sanctum::{Admitted, Attach, Caller, Cleared, Grant, RawCall, RawSubject, Sanctum};
use serde_json::json;
use serde_json::value::to_raw_value;

static_assertions::assert_not_impl_any!(Admitted<ChannelPair>: Clone);
static_assertions::assert_not_impl_any!(Grant<SystemCards>: Clone);
static_assertions::assert_not_impl_any!(Allowed: Clone, Default);
static_assertions::assert_not_impl_any!(Confirmed: Clone, Default);
static_assertions::assert_not_impl_any!(Cleared<'static>: Clone, Default);

const BOT: &str = "ent_01a09fee-045b-770b-b745-a62792bb8798";

fn raw(args: serde_json::Value) -> RawCall {
    RawCall::new(to_raw_value(&args).unwrap().into())
}

fn pair() -> serde_json::Value {
    json!({ "platform": "telegram", "bot": BOT })
}

async fn refused(caller: &Caller, args: serde_json::Value) -> Refusal {
    let sanctum = AllowGate::default().sanctum(Parts::default());
    let admitted = sanctum.gate().admit::<ChannelPair>(caller, raw(args)).await;
    admitted.map(drop).unwrap_err()
}

#[tokio::test]
async fn an_admitted_call_enters_its_own_athanor_and_no_other() {
    let me = people().seated[0];
    let args: ChannelPairArgs = serde_json::from_value(pair()).unwrap();
    let call = AllowGate::admit::<ChannelPair>(&testing::person(me), &args).await;
    assert_eq!(call.person(), me);
    assert_eq!(call.args().bot.to_string(), BOT);

    let store = arca::testkit::store();
    let entered = store.write(Lane::Normal, move |tx| {
        let grant = call.enter(tx)?;
        let own = tx.athanor(&grant).scope();
        let seat = call.seat(tx, people().thread)?;
        assert_eq!(seat.person(), me);
        let elsewhere = call.seat(tx, prima::SharedThreadId::mint(1, [9; 10]));
        assert_eq!(elsewhere.map(drop).unwrap_err().class, Class::NotFound);
        Ok::<_, Refusal>(own)
    });
    assert_eq!(entered.await, Ok(ScopeId::Athanor(testing::athanor_of(me))));
}

#[tokio::test]
async fn an_administrator_sits_nowhere() {
    let args: ChannelPairArgs = serde_json::from_value(pair()).unwrap();
    let caller = testing::person(people().administrator);
    let call = AllowGate::admit::<ChannelPair>(&caller, &args).await;
    let store = arca::testkit::store();
    let seat = store.read(move |tx| call.seat(tx, people().thread).map(drop));
    assert_eq!(seat.await.unwrap_err().class, Class::NotFound);
}

#[tokio::test]
async fn arguments_are_held_to_their_schema_before_anyone_decides() {
    let me = testing::person(people().seated[0]);
    for args in [
        json!({}),
        json!({ "platform": "telegram" }),
        json!({ "platform": "telegram", "bot": null }),
        json!({ "platform": "telegram", "bot": BOT, "x_unknown": 1 }),
        json!({ "platform": "irc", "bot": BOT }),
        json!({ "platform": "telegram", "bot": BOT.replace("ent_", "usr_") }),
        json!([]),
    ] {
        let why = refused(&me, args.clone()).await;
        assert_eq!(
            (why.class, why.stage),
            (Class::InvalidArgument, Stage::Shaped),
            "{args}"
        );
        // What was wrong is said without repeating it.
        assert!(!why.message.contains("irc"), "{why}");
    }
}

#[tokio::test]
async fn an_operation_is_not_there_on_another_plane() {
    let turn = Caller::turn(sanctum::TurnProof {
        turn: prima::TurnId::mint(1, [1; 10]),
        fence: 1,
        person: people().seated[0],
    });
    assert_eq!(turn.plane(), Plane::Turn);
    let why = refused(&turn, pair()).await;
    assert_eq!((why.class, why.stage), (Class::NotFound, Stage::Known));
}

#[tokio::test]
async fn a_refusal_is_the_one_the_test_gave() {
    let refusal = Refusal::new(
        Class::RateLimited,
        prima::Reason::new("slow_down"),
        "Wait a little.",
    );
    let sanctum = RefuseGate(refusal.clone()).sanctum(Parts::default());
    let me = testing::person(people().seated[0]);
    let admitted = sanctum.gate().admit::<ChannelPair>(&me, raw(pair())).await;
    assert_eq!(admitted.map(drop), Err(refusal.clone()));
    let subject = RawSubject(to_raw_value(&json!({})).unwrap().into());
    let opened = sanctum.gate().open::<SystemCards>(&me, subject).await;
    assert_eq!(opened.map(drop), Err(refusal));
}

#[tokio::test]
async fn a_name_nobody_has_is_not_found() {
    let sanctum = AllowGate::default().sanctum(Parts::default());
    let me = testing::channel(StandingId::mint(1, [1; 10]), people().seated[0]);
    let name = OpName::parse("nobody.knows").unwrap();
    let outcome = sanctum.gate().dispatch(&me, name, raw(json!({}))).await;
    assert_eq!(outcome.map(drop).unwrap_err().class, Class::NotFound);
}

#[test]
fn a_sealed_secret_never_shows() {
    let args: sanctum::ops::VaultPutArgs = serde_json::from_value(json!({
        "entry": BOT, "revision": 1, "name": "Key", "kind": "api_key", "disclosable": false,
        "destination": {
            "hosts": ["api.example.com"], "scheme": "https", "port": 443, "methods": ["POST"],
            "paths": []
        },
        "sealed": { "kid": "k1", "enc": "x".repeat(87), "ciphertext": "canary".repeat(4) }
    }))
    .unwrap();
    assert!(!format!("{args:?}").contains("canary"));
    assert_eq!(
        <VaultPut as prima::Operation>::DECL.fresh,
        Some(prima::op::Fresh::CredentialEntry)
    );
    assert_eq!(prima::op::Bounded::check(&args), Ok(()));
}

fn line(number: u64, kind: LineKind) -> Line {
    Line {
        by: Actor::Person(people().seated[0]),
        number,
        manifest: Digest::of(b"manifest"),
        digest: Digest::of(b"what is about to be done"),
        kind,
        facts: Vec::new(),
    }
}

fn to_example() -> Destination {
    Destination {
        hosts: vec![HostPattern::parse("api.example.com").unwrap()],
        scheme: Scheme::Https,
        port: 443,
        methods: vec![Method::Post],
        paths: Vec::new(),
    }
}

fn request() -> Attach {
    let template = Template::parse("Bearer {}").unwrap();
    Attach {
        head: RequestHead {
            method: Method::Post,
            url: "https://api.example.com/v1/chat".to_owned(),
            headers: Vec::new(),
        },
        address: "1.1.1.1:443".parse().unwrap(),
        placement: Placement::Header {
            name: "authorization".to_owned(),
            template,
        },
        limits: SendLimits {
            request_bytes: 1,
            response_bytes: 64,
            timeout_ms: 1_000,
        },
        body: b"{}".to_vec(),
    }
}

/// What `script` decides of `lines`, one after another in one transaction.
async fn decided(sanctum: &Sanctum, lines: Vec<Line>) -> Vec<Checked> {
    let cards = sanctum.cards();
    let decide = move |tx: &arca::WriteTx<'_>| {
        lines
            .into_iter()
            .map(|line| cards.check(tx, line))
            .collect::<Result<Vec<_>, Refusal>>()
    };
    sanctum.store().write(Lane::Normal, decide).await.unwrap()
}

#[tokio::test]
async fn an_allowed_line_sends_its_credential_once() {
    let head = Answer::Head {
        status: 200,
        headers: Vec::new(),
    };
    let fake = FakeCustody::default()
        .answers_with(Ok(head), vec![b"one".to_vec(), b"two".to_vec()])
        .answers(Ok(Answer::Refused {
            why: TellerRefusal::DestinationMismatch,
        }));
    let sanctum = AllowGate::default().sanctum(Parts {
        custody: fake.custody(),
        ..Parts::default()
    });
    let kind = LineKind::Credential {
        need: "api_key".to_owned(),
        destination: to_example(),
    };
    let lines = vec![line(1, kind.clone()), line(2, kind.clone()), line(3, kind)];
    let mut allowed = Vec::new();
    for checked in decided(&sanctum, lines).await {
        let Checked::Allowed(permission) = checked else {
            panic!("not allowed")
        };
        allowed.push(permission);
    }
    let mut allowed = allowed.into_iter();

    let mut sent = sanctum
        .custody()
        .send(allowed.next().unwrap(), request())
        .await
        .unwrap();
    assert_eq!(sent.status, 200);
    assert_eq!(sent.body.next().await, Some(Ok(b"one".to_vec())));
    assert_eq!(sent.body.next().await, Some(Ok(b"two".to_vec())));
    assert_eq!(sent.body.next().await, None);

    let refused = sanctum
        .custody()
        .send(allowed.next().unwrap(), request())
        .await;
    assert_eq!(refused.map(drop).unwrap_err().class, Class::Forbidden);
    // Past its script the teller is one that is not there.
    let unscripted = sanctum
        .custody()
        .send(allowed.next().unwrap(), request())
        .await;
    assert_eq!(unscripted.map(drop).unwrap_err().class, Class::Unavailable);

    let asked = fake.asked();
    assert_eq!(asked.len(), 3);
    let Job::Send { binding, .. } = &asked[0] else {
        panic!("{:?}", asked[0])
    };
    assert_eq!(binding.destination, to_example());
}

#[tokio::test]
async fn a_line_without_a_credential_attaches_none() {
    let fake = FakeCustody::default();
    let sanctum = AllowGate::default().sanctum(Parts {
        custody: fake.custody(),
        ..Parts::default()
    });
    let http = LineKind::Http {
        host: "example.com".to_owned(),
    };
    let mut checked = decided(&sanctum, vec![line(1, http)]).await;
    let Some(Checked::Allowed(allowed)) = checked.pop() else {
        panic!("not allowed")
    };
    assert!(sanctum.custody().send(allowed, request()).await.is_err());
    assert!(fake.asked().is_empty());
}

#[tokio::test]
async fn lines_are_answered_in_the_order_of_the_script() {
    let card = prima::CardId::mint(1, [1; 10]);
    let no = Refusal::new(Class::Forbidden, prima::Reason::new("denied"), "No.");
    let script = [
        LineAnswer::Ask(card),
        LineAnswer::Allow,
        LineAnswer::Refuse(no.clone()),
    ];
    let sanctum = AllowGate::lines(script).sanctum(Parts::default());
    let http = LineKind::Http {
        host: "example.com".to_owned(),
    };
    let lines = (1..=4).map(|number| line(number, http.clone())).collect();
    let checked = decided(&sanctum, lines).await;
    assert!(matches!(checked[0], Checked::Asked(asked) if asked == card));
    assert!(matches!(checked[1], Checked::Allowed(_)));
    assert!(matches!(&checked[2], Checked::Refused(why) if *why == no));
    assert!(matches!(checked[3], Checked::Refused(_)));
}

#[tokio::test]
async fn a_teller_is_greeted() {
    let intake = IntakeKey {
        kid: "k1".to_owned(),
        public_key: "x".repeat(87),
    };
    let hello = |v: &str| Answer::Hello {
        v: v.to_owned(),
        floor: Some(Generation::FIRST),
        intake: intake.clone(),
    };
    let fake = FakeCustody::default()
        .answers(Ok(hello(VERSION)))
        .answers(Ok(hello("other/v9")));
    let (custody, home) = (fake.custody(), HomeId::mint([0; 10]));
    let floor = custody.hello(home, None).await.unwrap();
    assert_eq!(floor.floor, Some(Generation::FIRST));
    assert_eq!(
        custody.hello(home, None).await.unwrap_err().class,
        Class::Internal
    );
}

#[tokio::test]
async fn a_test_awaits_the_work_it_was_handed() {
    let tasks = Arc::new(Inline::default());
    let sanctum = AllowGate::default().sanctum(Parts {
        tasks: tasks.clone(),
        ..Parts::default()
    });
    let (inner, outer) = (tasks.clone(), sanctum.tasks().clone());
    outer.effect(
        "first",
        Box::pin(async move { inner.effect("second", Box::pin(async {})) }),
    );
    assert_eq!(tasks.settle().await, ["first", "second"]);

    outer.run(
        "sweep",
        Box::new(|token| {
            Box::pin(async move {
                token.cancelled().await;
                prima::task::Exit::Done
            })
        }),
    );
    let (canceller, work) = tasks.take("sweep").unwrap();
    canceller.cancel();
    assert_eq!(work.await, prima::task::Exit::Done);
    assert!(tasks.take("sweep").is_none());
}

#[test]
fn a_thread_is_named_by_either_kind_of_id() {
    assert!(ThreadRef::parse(&people().thread.to_string()).is_ok());
}

#[test]
fn the_tables_are_sanctums() {
    assert_eq!(sanctum::DOMAIN.prefix, "sanctum_");
}
