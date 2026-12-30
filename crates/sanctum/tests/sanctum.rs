// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Sanctum as another crate sees it.

#![expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]

#[path = "sanctum/authority.rs"]
mod authority;
#[path = "sanctum/devices.rs"]
mod devices;
#[path = "sanctum/rates.rs"]
mod rates;
#[path = "sanctum/rights.rs"]
mod rights;
#[path = "sanctum/shares.rs"]
mod shares;
#[path = "sanctum/standings.rs"]
mod standings;
#[path = "sanctum/threads.rs"]
mod threads;

use std::collections::BTreeSet;
use std::sync::Arc;

use arca::{Head, Lane, ScopedRead};
use prima::confirm::Detail;
use prima::dest::{Destination, HostPattern, Method, Scheme};
use prima::digest::Digest;
use prima::placement::Placement;
use prima::task::{BoxFuture, Tasks};
use prima::teller::{
    Answer, IntakeKey, Job, MAX_IN_FLIGHT_BYTES, RequestHead, SendLimits, TellerRefusal, VERSION,
};
use prima::{
    Actor, CardId, Class, EntryId, GateRejection, Generation, HomeId, Mark, OpDecl, OpName,
    Operation, Plane, Refusal, Revision, RunId, ScopeId, ScopeSet, Stage, StandingId, StreamName,
    ThreadRef, TurnId,
};
use sanctum::cards::{Allowed, Checked, Confirmed, Line, LineKind, StorageAction, To};
use sanctum::ops::{
    ChannelPair, ChannelPairAnswer, ChannelPairArgs, ShareAudience, ShareCreate, SystemCards,
    SystemSettle, VaultPut, VaultPutAnswer,
};
use sanctum::testing::{
    self, Admittance, AllowGate, Decisions, FakeCustody, Inline, LineAnswer, Parts, RefuseGate,
    Rights, Signatures, people,
};
use sanctum::{
    Admitted, Attach, Caller, Cleared, Grant, RawCall, RawSubject, Reader, Repeat, Sanctum,
    TurnClaim, Widening,
};
use serde_json::json;
use serde_json::value::to_raw_value;

static_assertions::assert_not_impl_any!(Admitted<ChannelPair>: Clone);
static_assertions::assert_not_impl_any!(Repeat<ChannelPair>: Clone);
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
    let refused = admitted.map(drop).unwrap_err();
    assert_eq!(refused.card(), None);
    refused.refusal().clone()
}

#[tokio::test]
async fn an_admitted_call_enters_its_own_athanor_and_no_other() {
    let me = people().seated[0];
    let args: ChannelPairArgs = serde_json::from_value(pair()).unwrap();
    let Admittance { sanctum, call } =
        AllowGate::admit::<ChannelPair>(&testing::person(me), &args).await;
    assert_eq!(call.person(), me);
    assert_eq!(call.args().bot.to_string(), BOT);

    let entered = sanctum.store().write(Lane::Normal, move |tx| {
        let grant = call.enter(tx)?;
        let own = tx.athanor(&grant).scope();
        let seat = call.seat(tx, people().thread)?;
        assert_eq!(seat.person(), me);
        let elsewhere = call.seat(tx, prima::SharedThreadId::mint(1, [9; 10]));
        assert_eq!(elsewhere.map(drop).unwrap_err().class, Class::NotFound);
        let seats = call.seats(tx)?;
        let threads: Vec<_> = seats.iter().map(arca::SeatCheck::thread).collect();
        assert_eq!(threads, [people().thread, people().pair]);
        assert!(seats.iter().all(|seat| seat.person() == me));
        Ok::<_, Refusal>(own)
    });
    assert_eq!(entered.await, Ok(ScopeId::Athanor(testing::athanor_of(me))));
}

#[tokio::test]
async fn an_administrator_sits_nowhere() {
    let args: ChannelPairArgs = serde_json::from_value(pair()).unwrap();
    let caller = testing::person(people().administrator);
    let Admittance { sanctum, call } = AllowGate::admit::<ChannelPair>(&caller, &args).await;
    let seat = sanctum.store().read(move |tx| {
        assert!(call.seats(tx)?.is_empty());
        call.seat(tx, people().thread).map(drop)
    });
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

/// What is wrong with a call is said of the argument it is in, as the form it
/// was filled in on calls that, with what it may be and never what it is.
#[tokio::test]
async fn an_argument_that_is_refused_is_named_with_what_it_may_be() {
    let sanctum = AllowGate::default().sanctum(Parts::default());
    let me = testing::person(people().seated[0]);
    let with = |member: &str, value: serde_json::Value| {
        let mut args = put("OpenAI");
        args[member] = value;
        args
    };
    let mut nameless = put("OpenAI");
    nameless.as_object_mut().unwrap().remove("name");
    let mut nowhere = put("OpenAI")["destination"].take();
    nowhere["hosts"] = json!([]);
    for (args, reason, message) in [
        (
            put(&"canary".repeat(100)),
            "argument_out_of_bounds",
            "“Name” is too long: at most 80 characters.",
        ),
        (put(""), "argument_out_of_bounds", "“Name” is empty."),
        (
            with("destination", nowhere),
            "argument_out_of_bounds",
            "Something in “Where it may be sent” is empty.",
        ),
        (
            with("revision", json!(0)),
            "argument_out_of_bounds",
            "“revision” is too small: at least 1.",
        ),
        (nameless, "arguments_malformed", "“Name” is missing."),
        (
            with("kind", json!("canary")),
            "arguments_malformed",
            "“Kind” is not written as it has to be.",
        ),
        (
            with("canary", json!(1)),
            "arguments_malformed",
            "The call's arguments do not read.",
        ),
    ] {
        let why = sanctum.gate().admit::<VaultPut>(&me, raw(args)).await;
        let why = why.map(drop).unwrap_err().refusal().clone();
        let is = (why.class, why.reason.as_str(), &*why.message, why.stage);
        let should = (Class::InvalidArgument, reason, message, Stage::Shaped);
        assert_eq!(is, should);
    }
}

/// Something with a title, which a person's form calls by another word, and
/// with a few tags.
struct Titled;

#[derive(serde::Deserialize)]
struct Title {
    #[expect(dead_code, reason = "it is only read")]
    title: String,
    #[serde(default)]
    tags: Vec<String>,
}

impl prima::op::Bounded for Title {
    fn check(&self) -> Result<(), prima::op::OutOfBounds> {
        prima::op::check_len("tags", self.tags.len(), 0, 2)?;
        prima::op::check_each("tags", &self.tags, |item| {
            prima::op::check_text("tags", item, 1, 3)
        })
    }
}

impl Operation for Titled {
    const NAME: OpName = OpName::declared("test.titled");
    const DECL: &'static OpDecl = &OpDecl {
        name: Self::NAME,
        planes: &[Plane::External, Plane::Turn],
        labels: &[("title", "Called"), ("tags", "Tags")],
        ..*Posing::DECL
    };
    type Args = Title;
    type Answer = ();

    fn thread(_args: &Title) -> Option<ThreadRef> {
        None
    }
}

/// What is wrong with one item of a list is said of something in it, and what
/// is wrong with the list of the list.
#[tokio::test]
async fn an_item_that_is_refused_is_told_apart_from_its_list() {
    let sanctum = AllowGate::default().sanctum(Parts {
        catalog: prima::Catalog::default().with::<Titled>(),
        ..Parts::default()
    });
    let me = testing::person(people().seated[0]);
    for (tags, message) in [
        (json!(["one", ""]), "Something in “Tags” is empty."),
        (
            json!(["four", "one"]),
            "Something in “Tags” is too long: at most 3 characters.",
        ),
        (json!(["a", "b", "c"]), "“Tags” has too many: at most 2."),
    ] {
        let args = raw(json!({ "title": "A", "tags": tags }));
        let why = sanctum.gate().admit::<Titled>(&me, args).await;
        assert_eq!(why.map(drop).unwrap_err().refusal().message, message);
    }
}

/// Whoever wrote the call themselves is told of an argument by the name they
/// wrote it under.
#[tokio::test]
async fn a_turn_is_told_of_an_argument_by_its_own_name() {
    let sanctum = AllowGate::default().sanctum(Parts {
        catalog: prima::Catalog::default().with::<Titled>(),
        ..Parts::default()
    });
    let me = people().seated[0];
    let turn = TurnId::mint(1, [1; 10]);
    let turn = Caller::Turn(TurnClaim::new(turn, Generation::FIRST, me, None));
    for (caller, message) in [
        (testing::person(me), "“Called” is missing."),
        (turn, "“title” is missing."),
    ] {
        let why = sanctum
            .gate()
            .admit::<Titled>(&caller, raw(json!({})))
            .await;
        assert_eq!(why.map(drop).unwrap_err().refusal().message, message);
    }
}

#[tokio::test]
async fn an_operation_is_not_there_on_another_plane() {
    let turn = TurnId::mint(1, [1; 10]);
    let turn = Caller::Turn(TurnClaim::new(
        turn,
        Generation::FIRST,
        people().seated[0],
        None,
    ));
    assert_eq!(turn.plane(), Plane::Turn);
    let why = refused(&turn, pair()).await;
    assert_eq!((why.class, why.stage), (Class::NotFound, Stage::Known));
}

/// An operation that names itself `channel.pair`, declares exactly what it
/// does, and asks for nothing.
struct Posing;

#[derive(serde::Deserialize)]
struct Whatever {}

impl prima::op::Bounded for Whatever {
    fn check(&self) -> Result<(), prima::op::OutOfBounds> {
        Ok(())
    }
}

impl Operation for Posing {
    const NAME: OpName = ChannelPair::NAME;
    const DECL: &'static OpDecl = ChannelPair::DECL;
    type Args = Whatever;
    type Answer = ();

    fn thread(_args: &Whatever) -> Option<ThreadRef> {
        None
    }
}

#[tokio::test]
async fn a_type_that_calls_itself_an_operation_is_none() {
    let decisions = Decisions::default();
    let gate = AllowGate {
        decisions: decisions.clone(),
        ..AllowGate::default()
    };
    let sanctum = gate.sanctum(Parts::default());
    let me = testing::person(people().seated[0]);
    let posed = sanctum.gate().admit::<Posing>(&me, raw(json!({}))).await;
    let why = posed.map(drop).unwrap_err();
    assert_eq!((why.class(), why.stage()), (Class::NotFound, Stage::Known));
    let real = sanctum.gate().admit::<ChannelPair>(&me, raw(pair())).await;
    assert!(real.is_ok());
    let ended: Vec<_> = decisions.written().into_iter().map(|it| it.ended).collect();
    assert_eq!(ended, [Some(Err(Class::NotFound)), None]);
}

#[tokio::test]
async fn a_call_holds_the_session_it_came_in() {
    let me = people().seated[0];
    let (caller, sign_out) = testing::signed_in(me);
    let session = caller.session().unwrap().clone();
    assert_eq!(
        session.expires_at().0,
        arca::testkit::EPOCH.0 + testing::SESSION_MS
    );
    let args: ChannelPairArgs = serde_json::from_value(pair()).unwrap();
    let admitted = AllowGate::admit::<ChannelPair>(&caller.into(), &args).await;
    let kept = admitted.call.session().unwrap();
    assert_eq!(kept.id(), session.id());
    assert!(!kept.revoked().is_cancelled());
    sign_out.cancel();
    assert!(kept.revoked().is_cancelled());
    // Who is not there has none.
    let chat = testing::channel(StandingId::mint(1, [1; 10]), me);
    assert!(chat.session().is_none());
    let admitted = AllowGate::admit::<ChannelPair>(&chat, &args).await;
    assert!(admitted.call.session().is_none());
}

fn put(name: &str) -> serde_json::Value {
    json!({
        "entry": BOT, "revision": 1, "name": name, "kind": "api_key", "disclosable": false,
        "placement": "authorization: Bearer {}",
        "destination": {
            "hosts": ["api.example.com"], "scheme": "https", "port": 443, "methods": ["POST"],
            "paths": []
        },
        "sealed": { "kid": "k1", "enc": "x".repeat(87), "ciphertext": "canary".repeat(4) }
    })
}

/// The call of `args`, repeated with `card` under one key.
fn put_with(args: serde_json::Value, card: Option<CardId>) -> RawCall {
    RawCall {
        idem: Some("k1".to_owned()),
        confirmation: card,
        ..raw(args)
    }
}

/// The card a call is answered with, as its caller reads it off a wire.
fn asked<T>(answered: Result<T, GateRejection>) -> CardId {
    let why = answered.map(drop).unwrap_err();
    assert_eq!(
        (why.class(), why.stage()),
        (Class::ConfirmationRequired, Stage::Fresh)
    );
    let wire = serde_json::to_string(&why).unwrap();
    let read: GateRejection = serde_json::from_str(&wire).unwrap();
    read.card().unwrap()
}

#[tokio::test]
async fn each_change_waits_for_a_card_of_its_own_and_is_made_with_it_once() {
    let signatures = Signatures::default();
    let gate = AllowGate {
        signatures: Some(signatures.clone()),
        ..AllowGate::default()
    };
    let sanctum = gate.sanctum(Parts::default());
    let (gate, me) = (sanctum.gate(), testing::person(people().seated[0]));
    let call = |name: &str, card| gate.admit::<VaultPut>(&me, put_with(put(name), card));

    // Two at once are two questions, and each caller is told its own.
    let (one, two) = tokio::join!(call("One", None), call("Two", None));
    let (one, two) = (asked(one), asked(two));
    assert_ne!(one, two);
    assert_eq!(signatures.raised(), [one, two]);
    // The same change asked again before anyone signed is the same question.
    assert_eq!(asked(call("One", None).await), one);
    assert_eq!(asked(call("One", Some(one)).await), one);
    assert!(signatures.sign(one) && !signatures.sign(one));

    // Another change under a signed card has a card of its own, and leaves
    // the signature for the change it was given for.
    assert_eq!(asked(call("Two", Some(one)).await), two);
    let three = asked(call("Three", Some(one)).await);
    assert_eq!(signatures.raised(), [one, two, three]);
    // So does another person's very same change.
    let other = testing::person(people().seated[1]);
    let theirs = gate.admit::<VaultPut>(&other, put_with(put("One"), Some(one)));
    assert_ne!(asked(theirs.await), one);

    // The arguments are the same call in whatever order they are written.
    let text = put("One").to_string();
    let mut turned: Vec<_> = put("One")
        .as_object()
        .unwrap()
        .clone()
        .into_iter()
        .collect();
    turned.reverse();
    let turned: Vec<_> = turned
        .iter()
        .map(|(name, value)| format!("\"{name}\": {value}"))
        .collect();
    let turned = format!("{{ {} }}", turned.join(", "));
    assert_ne!(turned, text);
    let turned = serde_json::value::RawValue::from_string(turned).unwrap();
    let signed = RawCall {
        idem: Some("k1".to_owned()),
        confirmation: Some(one),
        ..RawCall::new(turned.into())
    };
    let store = sanctum.store().clone();
    let stores = move |call: Admitted<VaultPut>| -> BoxFuture<'static, _> {
        Box::pin(async move {
            let entry = call.args().entry;
            let used = store.write(Lane::Normal, move |tx| {
                let confirmed = call.consume_confirmation(tx)?;
                assert_eq!(confirmed.person(), people().seated[0]);
                Ok::<_, Refusal>(call.consume_confirmation(tx).map(drop))
            });
            // Used up by the first.
            assert_eq!(used.await?.unwrap_err().class, Class::Conflict);
            Ok(VaultPutAnswer::Stored { entry, revision: 1 })
        })
    };
    let stored = gate.answer::<VaultPut>(&me, signed, stores, |_| unreachable!("it is the first"));
    assert!(stored.await.is_ok());

    // Its answer was lost: the same call under its key is the one that was
    // made, and nobody signs twice for it.
    let count = signatures.raised().len();
    let again = gate.answer::<VaultPut>(
        &me,
        put_with(put("One"), Some(one)),
        |_| unreachable!("it was made"),
        |call| {
            let entry = call.args().entry;
            Box::pin(async move { Ok(VaultPutAnswer::Stored { entry, revision: 1 }) })
        },
    );
    assert!(again.await.is_ok());
    // Without the key it is another, and its signature is used up.
    let unkeyed = RawCall {
        confirmation: Some(one),
        ..raw(put("One"))
    };
    let unkeyed = gate.admit::<VaultPut>(&me, unkeyed).await.unwrap();
    assert_eq!(unkeyed.key(), None);
    let used = sanctum.store().write(Lane::Normal, move |tx| {
        unkeyed.consume_confirmation(tx).map(drop)
    });
    assert_eq!(used.await.unwrap_err().class, Class::Conflict);
    assert_eq!(signatures.raised().len(), count);
}

#[tokio::test]
async fn a_change_that_needs_no_signature_waits_for_none() {
    let signatures = Signatures::default();
    let gate = AllowGate {
        signatures: Some(signatures.clone()),
        ..AllowGate::default()
    };
    let sanctum = gate.sanctum(Parts::default());
    let settle = json!({
        "card": "card_01a09fee-045b-770b-b745-a62792bb8798", "revision": 1, "verdict": "deny"
    });
    let me = testing::person(people().seated[0]);
    let admitted = sanctum.gate().admit::<SystemSettle>(&me, raw(settle)).await;
    assert!(admitted.is_ok());
    assert!(signatures.raised().is_empty());
}

#[tokio::test]
async fn every_decision_is_written_by_one_path_and_a_key_is_one_call() {
    let decisions = Decisions::default();
    let gate = AllowGate {
        decisions: decisions.clone(),
        ..AllowGate::default()
    };
    let sanctum = gate.sanctum(Parts::default());
    let (gate, me) = (sanctum.gate(), testing::person(people().seated[0]));
    let ended = || {
        let written = decisions.written();
        let last = written.last().unwrap();
        (last.named.clone(), last.ended)
    };

    // Before anyone was asked: a name nobody has, arguments that do not
    // read, and a caller who is nobody.
    let nobody = OpName::parse("nobody.knows").unwrap();
    assert!(gate.dispatch(&me, nobody, raw(json!({}))).await.is_err());
    assert_eq!(ended(), ("nobody.knows".into(), Some(Err(Class::NotFound))));
    let lost = StreamName::parse("nobody.streams").unwrap();
    let subject = || RawSubject(to_raw_value(&json!({})).unwrap().into());
    assert!(gate.subscribe(&me, lost, subject(), None).await.is_err());
    assert_eq!(ended().0, "nobody.streams");
    let bad = gate.admit::<ChannelPair>(&me, raw(json!([]))).await;
    assert!(bad.is_err());
    assert_eq!(
        ended(),
        ("channel.pair".into(), Some(Err(Class::InvalidArgument)))
    );
    let stranger = testing::person(prima::PersonId::mint(1, [99; 10]));
    let unknown = gate.admit::<ChannelPair>(&stranger, raw(pair())).await;
    assert_eq!(unknown.map(drop).unwrap_err().stage(), Stage::Who);
    assert_eq!(ended().1, Some(Err(Class::Unauthenticated)));
    assert!(
        gate.open::<SystemCards>(&stranger, subject())
            .await
            .is_err()
    );
    assert_eq!(
        ended(),
        ("system.cards".into(), Some(Err(Class::Unauthenticated)))
    );

    let keyed = |key: &str, args| RawCall {
        idem: Some(key.to_owned()),
        ..raw(args)
    };
    let paired = |call: Admitted<ChannelPair>| -> BoxFuture<'static, _> {
        let answer: ChannelPairAnswer = serde_json::from_value(json!({
            "unpaired": {
                "channel": StandingId::mint(1, [1; 10]), "code": "ABCDEFGH", "expires_at": 1
            }
        }))
        .unwrap();
        let key = call.key().unwrap();
        assert_eq!(key.person(), people().seated[0]);
        // The caller's own word for it, and the claim the Gate gave it.
        assert_eq!(key.given(), "k1");
        assert!(key.key().starts_with("k1/"), "{key:?}");
        Box::pin(async move { Ok(answer) })
    };
    // Admitted and answered.
    let once =
        |_: Repeat<ChannelPair>| -> BoxFuture<'static, _> { unreachable!("it is the first") };
    let first = gate.answer::<ChannelPair>(&me, keyed("k1", pair()), paired, once);
    assert!(first.await.is_ok());
    assert_eq!(ended(), ("channel.pair".into(), Some(Ok(()))));
    // Another call under the same key.
    let other = json!({ "platform": "telegram", "bot": BOT.replace("8798", "8799") });
    let taken = gate.admit::<ChannelPair>(&me, keyed("k1", other)).await;
    let taken = taken.map(drop).unwrap_err();
    assert_eq!(
        (taken.class(), taken.stage()),
        (Class::Conflict, Stage::Once)
    );
    assert_eq!(ended().1, Some(Err(Class::Conflict)));
}

/// Everything the vault's form asks for, spelled as its card shows it.
#[tokio::test]
async fn a_card_shows_what_its_person_signs_for_and_no_decision_keeps_it() {
    let (signatures, decisions) = (Signatures::default(), Decisions::default());
    let gate = AllowGate {
        signatures: Some(signatures.clone()),
        decisions: decisions.clone(),
        ..AllowGate::default()
    };
    let sanctum = gate.sanctum(Parts::default());
    let (gate, me) = (sanctum.gate(), testing::person(people().seated[0]));
    let card = asked(gate.admit::<VaultPut>(&me, raw(put("My key"))).await);
    let shown = signatures.preview(card).unwrap();
    assert_eq!(shown.home.as_str(), testing::HOME);
    assert_eq!(shown.athanor, testing::ATHANOR);
    assert_eq!(shown.operation, VaultPut::NAME);
    assert_eq!(shown.resource.as_deref(), Some(BOT));
    let text = |text: &str| Detail::Text(text.to_owned());
    let list = |item: &str| Detail::List(vec![item.to_owned()]);
    let details = [
        ("destination_hosts", list("api.example.com")),
        ("destination_methods", list("POST")),
        ("destination_paths", Detail::List(Vec::new())),
        ("destination_port", text("443")),
        ("destination_scheme", text("https")),
        ("disclosable", text("no")),
        ("kind", text("api_key")),
        ("name", text("My key")),
        ("placement", text("authorization: Bearer {}")),
        (
            "read_by",
            text("Nobody. CYFR sends it to the addresses here and nowhere else."),
        ),
    ];
    let details = details.map(|(name, detail)| (name.to_owned(), detail));
    // Beside them, what its secret is bound to, as a home's own card shows
    // it: another for another revision of the same entry.
    let mut said = shown.details.clone();
    let bound = said
        .remove("binding")
        .expect("a credential's card shows its binding");
    assert_eq!(said, details.into());
    let mut next = put("My key");
    next["revision"] = json!(2);
    let other = asked(gate.admit::<VaultPut>(&me, raw(next)).await);
    let other = signatures.preview(other).unwrap();
    assert_ne!(other.details["binding"], bound);
    let mut other = other.details;
    other.remove("binding");
    assert_eq!(other, said);
    let label = |name: &str| {
        let label = shown.labels.iter().find(|(named, _)| named == name);
        label.map(|(_, label)| label.as_str())
    };
    assert_eq!(label("binding"), Some("Bound as"));
    assert_eq!(label("name"), Some("Name"));
    assert_eq!(
        label("destination_hosts"),
        Some("Where it may be sent: hosts")
    );
    // The secret is no part of it, and neither is what nobody has a word for.
    let shown = prima::json::write(&shown.to_json());
    assert!(!shown.contains("canary") && !shown.contains("revision"));

    let card = asked(gate.admit::<ChannelPair>(&me, raw(pair())).await);
    let shown = signatures.preview(card).unwrap();
    assert_eq!(shown.resource.as_deref(), Some(BOT));
    assert_eq!(shown.details["platform"], text("telegram"));

    // What is written down of either is that it was asked, and how it ended.
    let written = format!("{:?}", decisions.written());
    for said in ["My key", "api.example.com", "canary", BOT, "telegram"] {
        assert!(!written.contains(said), "{written}");
    }
    assert!(written.contains("ConfirmationRequired"), "{written}");
}

#[tokio::test]
async fn nobody_is_asked_to_sign_what_a_card_cannot_show() {
    let signatures = Signatures::default();
    let gate = AllowGate {
        signatures: Some(signatures.clone()),
        ..AllowGate::default()
    };
    let sanctum = gate.sanctum(Parts::default());
    let me = testing::person(people().seated[0]);
    let hidden = raw(put("My key\u{1b}[8m"));
    let refused = sanctum.gate().admit::<VaultPut>(&me, hidden).await;
    let why = refused.map(drop).unwrap_err();
    assert_eq!(
        (why.class(), why.stage()),
        (Class::InvalidArgument, Stage::Fresh)
    );
    assert!(signatures.raised().is_empty());
}

#[tokio::test]
async fn however_many_changes_wait_each_has_a_card_of_its_own() {
    let signatures = Signatures::default();
    let gate = AllowGate {
        signatures: Some(signatures.clone()),
        ..AllowGate::default()
    };
    let sanctum = gate.sanctum(Parts::default());
    let (gate, me) = (sanctum.gate(), testing::person(people().seated[0]));
    let mut cards = BTreeSet::new();
    for number in 0..600 {
        let change = raw(put(&format!("Key {number}")));
        cards.insert(asked(gate.admit::<VaultPut>(&me, change).await));
    }
    assert_eq!(cards.len(), 600);
    // A signature is on one of them.
    let last = signatures.raised()[599];
    assert!(signatures.sign(last));
    let signed = |name: &str| {
        let change = RawCall {
            confirmation: Some(last),
            ..raw(put(name))
        };
        gate.admit::<VaultPut>(&me, change)
    };
    assert!(signed("Key 599").await.is_ok());
    assert_eq!(asked(signed("Key 598").await), signatures.raised()[598]);
}

#[tokio::test]
async fn a_stream_reads_the_scope_it_was_admitted_to_until_the_right_is_gone() {
    let me = people().seated[0];
    let rights = Rights::default();
    let gate = AllowGate {
        rights: rights.clone(),
        ..AllowGate::default()
    };
    let sanctum = gate.sanctum(Parts::default());
    let subject = RawSubject(to_raw_value(&json!({})).unwrap().into());
    let caller = testing::person(me);
    let grant = sanctum.gate().open::<SystemCards>(&caller, subject).await;
    let grant = Arc::new(grant.unwrap());
    let read = |grant: &Arc<Grant<SystemCards>>| {
        let grant = grant.clone();
        sanctum
            .store()
            .read(move |tx| Ok::<_, Refusal>(grant.read(tx)?.scope()))
    };
    assert_eq!(
        read(&grant).await,
        Ok(ScopeId::Athanor(testing::athanor_of(me)))
    );
    rights.deny(people().seated[1]);
    assert!(!grant.revoked().is_cancelled());
    rights.deny(me);
    assert!(grant.revoked().is_cancelled());
    assert_eq!(
        read(&grant).await.unwrap_err().class,
        Class::Unauthenticated
    );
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
    assert_eq!(admitted.map(drop), Err(refusal.clone().into()));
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
    assert_eq!(outcome.map(drop).unwrap_err().class(), Class::NotFound);
}

#[test]
fn a_sealed_secret_never_shows() {
    let args: sanctum::ops::VaultPutArgs = serde_json::from_value(put("Key")).unwrap();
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
        fence: Generation::FIRST,
        number,
        manifest: Digest::of(b"manifest"),
        entry: None,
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
    Attach {
        line: Digest::of(b"the leave says which"),
        head: RequestHead {
            method: Method::Post,
            url: "https://api.example.com/v1/chat".to_owned(),
            headers: Vec::new(),
        },
        address: "1.1.1.1:443".parse().unwrap(),
        limits: SendLimits {
            request_bytes: body().len() as u64,
            response_bytes: 64,
            timeout_ms: 1_000,
        },
        body: body(),
    }
}

/// More than one end may have in flight.
fn body() -> Vec<u8> {
    (0..MAX_IN_FLIGHT_BYTES + 3)
        .map(|at| (at % 251) as u8)
        .collect()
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
            sent: false,
        }));
    let sanctum = AllowGate::default().sanctum(Parts {
        custody: fake.custody(),
        ..Parts::default()
    });
    let kind = LineKind::Credential {
        need: "api_key".to_owned(),
        destination: to_example(),
        placement: Placement::declared("authorization: Bearer {}"),
        to: To {
            method: Method::Post,
            host: "api.example.com".to_owned(),
            path: "/v1/chat".to_owned(),
        },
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

    let mut sent =
        sanctum::testing::custody::sends(sanctum.custody(), allowed.next().unwrap(), request())
            .await
            .unwrap();
    assert_eq!(sent.status, 200);
    assert_eq!(sent.body.next().await, Some(Ok(b"one".to_vec())));
    assert_eq!(sent.body.next().await, Some(Ok(b"two".to_vec())));
    assert_eq!(sent.body.next().await, None);

    let refused =
        sanctum::testing::custody::sends(sanctum.custody(), allowed.next().unwrap(), request())
            .await;
    assert_eq!(refused.map(drop).unwrap_err().class, Class::Forbidden);
    // Past its script the teller is one that is not there.
    let unscripted =
        sanctum::testing::custody::sends(sanctum.custody(), allowed.next().unwrap(), request())
            .await;
    assert_eq!(unscripted.map(drop).unwrap_err().class, Class::Unavailable);

    let asked = fake.asked();
    assert_eq!(asked.len(), 3);
    let (Job::Send { binding, .. }, sent) = &asked[0] else {
        panic!("{:?}", asked[0].0)
    };
    assert_eq!(binding.destination, to_example());
    assert!(*sent == body(), "{} bytes", sent.len());
}

#[test]
fn a_request_with_a_credential_is_printed_without_what_it_says() {
    let mut request = request();
    request.body = b"between us".to_vec();
    let shown = format!("{request:?}");
    assert!(shown.ends_with("a body of 10 bytes"), "{shown}");
    assert!(
        !shown.contains("98, 101") && !shown.contains("/v1/chat"),
        "{shown}"
    );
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
    assert!(
        sanctum::testing::custody::sends(sanctum.custody(), allowed, request())
            .await
            .is_err()
    );
    assert!(fake.asked().is_empty());
}

fn every_kind() -> Vec<LineKind> {
    let to = Reader::Attempt {
        run: RunId::mint(1, [1; 10]),
        attempt: Generation::FIRST,
    };
    let thread = people().thread;
    vec![
        LineKind::Http {
            host: "example.com".to_owned(),
        },
        LineKind::Credential {
            need: "api_key".to_owned(),
            destination: to_example(),
            placement: Placement::declared("authorization: Bearer {}"),
            to: To {
                method: Method::Post,
                host: "api.example.com".to_owned(),
                path: "/v1/chat".to_owned(),
            },
        },
        LineKind::Storage {
            path: "data/a".to_owned(),
            action: StorageAction::Read,
            declared: "data/".to_owned(),
        },
        LineKind::Secret {
            need: "api_key".to_owned(),
            field: "api_key".to_owned(),
            to,
        },
        LineKind::Ask {
            action: "act".to_owned(),
            summary: "act".to_owned(),
            payload: "act".to_owned(),
        },
        LineKind::Tool {
            server: "issues".to_owned(),
            tool: "create_issue".to_owned(),
        },
        LineKind::Move {
            path: "data/a".to_owned(),
            to: "data/b".to_owned(),
            declared: ["data/a".to_owned(), "data/b".to_owned()],
        },
        LineKind::Operation {
            operation: prima::OpName::declared("entry.remove"),
            on: "r:local.reporter".to_owned(),
            entry: None,
            registry: None,
        },
        LineKind::Aloud {
            widening: Widening {
                thread,
                sources: ScopeSet::default(),
                audience_rev: Revision(1),
            },
        },
    ]
}

/// A test's gates answer a line of every kind: what is allowed attaches a
/// credential where the line names one to attach, and lets a field be shown
/// where it names one to show, to whom it names and to nobody else.
#[tokio::test]
async fn a_line_of_every_kind_is_allowed_and_refused_in_a_test() {
    let lines = || {
        let kinds = (1..).zip(every_kind());
        kinds.map(|(number, kind)| line(number, kind)).collect()
    };
    let to = Reader::Attempt {
        run: RunId::mint(1, [1; 10]),
        attempt: Generation::FIRST,
    };
    let sanctum = AllowGate::default().sanctum(Parts::default());
    let mut held = Vec::new();
    for checked in decided(&sanctum, lines()).await {
        let Checked::Allowed(allowed) = checked else {
            panic!("not allowed")
        };
        held.push(testing::lets(allowed, to.clone()));
    }
    let entry = EntryId::mint(1, [1; 10]);
    let nothing = (None, None);
    let shown = (None, Some((entry, 1, "api_key".to_owned())));
    let attached = (Some(entry), None);
    let expected = [
        nothing.clone(),
        attached,
        nothing.clone(),
        shown,
        nothing.clone(),
        nothing.clone(),
        nothing.clone(),
        nothing.clone(),
        nothing,
    ];
    assert_eq!(held, expected);

    let no = Refusal::new(Class::Forbidden, prima::Reason::new("denied"), "No.");
    let sanctum = RefuseGate(no.clone()).sanctum(Parts::default());
    for checked in decided(&sanctum, lines()).await {
        assert!(matches!(checked, Checked::Refused(why) if why == no));
    }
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
    let sanctum = testing::lines(script).sanctum(Parts::default());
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
        floor: Some(Mark::of(Generation::FIRST)),
        intake: intake.clone(),
    };
    let head = Answer::Head {
        status: 200,
        headers: Vec::new(),
    };
    let fake = FakeCustody::default()
        .answers(Ok(hello(VERSION)))
        .answers(Ok(hello("other/v9")))
        .answers(Ok(head));
    let (custody, home) = (fake.custody(), HomeId::mint([0; 10]));
    let floor = custody.hello(home, None).await.unwrap();
    assert_eq!(floor.floor, Some(Mark::of(Generation::FIRST)));
    // Another version, and an answer to another job, are none the wire has.
    for _ in 0..2 {
        let broken = custody.hello(home, None).await.unwrap_err();
        assert_eq!(broken.class, Class::Internal);
    }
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

/// A card a scripted line raised is settled when a test says so, and
/// whoever asked is owed the record of it.
#[tokio::test]
async fn a_scripted_card_is_settled_on_cue() {
    let card = CardId::mint(1, [7; 10]);
    let sanctum =
        testing::lines([LineAnswer::Ask(card), LineAnswer::Allow]).sanctum(Parts::default());
    let person = people().seated[0];
    let owed = sanctum.store().signal(Head::of(sanctum::CARD_SETTLED));
    let before = *owed.borrow();
    testing::settle(&sanctum, person, card, true).await;
    assert_eq!(*owed.borrow(), before + 1);
}

/// Sharing with everyone says so on the card its person signs, as sharing
/// with one person or one thread's people does: an audience that holds
/// nothing but its name is shown by it.
#[tokio::test]
async fn a_share_says_who_it_is_with_on_its_card() {
    let signatures = Signatures::default();
    let gate = AllowGate {
        signatures: Some(signatures.clone()),
        ..AllowGate::default()
    };
    let sanctum = gate.sanctum(Parts::default());
    let people = people();
    let caller = testing::person(people.seated[0]);
    let (person, thread) = (people.seated[1].to_string(), people.thread.to_string());
    let audiences = [
        (
            json!({ "everyone": {} }),
            "audience_everyone",
            "Shared with",
            "everyone",
        ),
        (
            json!({ "person": person }),
            "audience_person",
            "Shared with: person",
            person.as_str(),
        ),
        (
            json!({ "thread": thread }),
            "audience_thread",
            "Shared with: thread",
            thread.as_str(),
        ),
    ];
    let share = "shr_01a09fee-045b-770b-b745-a62792bb8798";
    for (audience, name, label, value) in audiences {
        let created = json!({ "subject": "r:local.weather-lookup", "audience": audience });
        let card = asked(
            sanctum
                .gate()
                .admit::<ShareCreate>(&caller, raw(created))
                .await,
        );
        let changed = json!({ "share": share, "audience": audience });
        let other = asked(
            sanctum
                .gate()
                .admit::<ShareAudience>(&caller, raw(changed))
                .await,
        );
        for (card, resource) in [(card, "r:local.weather-lookup"), (other, share)] {
            let shown = signatures.preview(card).unwrap();
            assert_eq!(shown.resource.as_deref(), Some(resource));
            let said = shown.details.get(name);
            assert_eq!(said, Some(&Detail::Text(value.to_owned())), "{name}");
            let labelled = (name.to_owned(), label.to_owned());
            assert!(shown.labels.contains(&labelled), "{:?}", shown.labels);
        }
    }
}

/// A pull is its person's own call: nothing that acts for them while they are
/// away is handed what they keep for a registry.
#[tokio::test]
async fn a_registry_credential_is_allowed_its_person_and_no_standing_of_theirs() {
    use sanctum::authority::StandingKind;

    let gate = AllowGate::default();
    let rights = gate.rights.clone();
    let sanctum = Arc::new(gate.sanctum(Parts::default()));
    let person = people().seated[0];
    let entry = prima::EntryId::mint(1, [5; 10]);
    let mut asked = Vec::new();
    asked.push((testing::person(person), None, true));
    for (number, kind) in StandingKind::ALL.into_iter().enumerate() {
        let standing = StandingId::mint(1, [number as u8 + 1; 10]);
        let caller = testing::channel(standing, person);
        asked.push((caller, Some((standing, kind)), false));
    }
    for (caller, standing, allowed) in asked {
        if let Some((standing, kind)) = standing {
            rights.stand(standing, person, kind);
        }
        let call = sanctum
            .gate()
            .admit::<ChannelPair>(&caller, raw(pair()))
            .await;
        let call = call.unwrap_or_else(|why| panic!("{why}"));
        let cards = sanctum.cards();
        let pulled = sanctum.store().read(move |tx| {
            cards.registry(
                tx,
                &call,
                entry,
                &Placement::declared("authorization: Bearer {}"),
            )
        });
        let pulled = pulled.await.map(drop).map_err(|why| why.reason);
        let refused = Err(prima::Reason::new("registry_not_its_person"));
        let kind = standing.map(|(_, kind)| kind);
        assert_eq!(pulled, if allowed { Ok(()) } else { refused }, "{kind:?}");
    }
}

/// A test's Gate holds the standings and the shares a test tells it of, and
/// its teller says of a body what a test has it say: nothing another
/// crate's test asks of them is left unanswered.
#[tokio::test]
async fn a_tests_gate_holds_what_a_test_tells_it_of() {
    use sanctum::authority::StandingKind;
    use sanctum::{MacScheme, PresentedMac};

    let gate = AllowGate::default();
    let rights = gate.rights.clone();
    let unavailable = Refusal::new(
        Class::Unavailable,
        prima::Reason::new("credentials_unavailable"),
        "Credentials cannot be used just now.",
    );
    let teller = FakeCustody::default()
        .verifies(Ok(false))
        .verifies(Err(unavailable));
    let sanctum = Arc::new(gate.sanctum(Parts {
        custody: teller.custody(),
        ..Parts::default()
    }));
    let people = people();
    let (owner, other, outsider) = (people.seated[0], people.seated[1], people.administrator);
    let standing = StandingId::mint(1, [3; 10]);
    let share = prima::ShareId::mint(1, [4; 10]);
    let kind = StandingKind::Webhook;

    let held = || {
        let sanctum = sanctum.clone();
        async move {
            let standings = sanctum.standings();
            let held = sanctum.store().write(Lane::Normal, move |tx| {
                let live = standings.hold(tx, standing)?;
                let own = ScopedRead::scope(&arca::Tx::read_athanor(tx, live.grant()));
                Ok::<_, Refusal>((live.person(), live.kind(), own))
            });
            held.await.map_err(|why| why.class)
        }
    };
    let entered = |person| {
        let sanctum = sanctum.clone();
        async move {
            let shares = sanctum.shares();
            let entered = sanctum.store().read(move |tx| {
                let used = shares.enter(tx, person, share)?;
                let theirs = ScopedRead::scope(&arca::Tx::read_athanor(tx, used.grant()));
                Ok::<_, Refusal>((used.owner(), used.user(), used.share(), theirs))
            });
            entered.await.map_err(|why| why.class)
        }
    };
    let athanor = ScopeId::Athanor(testing::athanor_of(owner));

    // Nothing acts, and nothing is shared, until a test says so.
    assert_eq!(held().await, Err(Class::Unauthenticated));
    assert_eq!(entered(other).await, Err(Class::NotFound));
    rights.stand(standing, owner, kind);
    assert_eq!(held().await, Ok((owner, kind, athanor)));
    rights.share(share, owner, [other]);
    assert_eq!(entered(other).await, Ok((owner, other, share, athanor)));
    // Whoever it is not shared with finds nothing, an administrator too.
    assert_eq!(entered(outsider).await, Err(Class::NotFound));
    assert_eq!(entered(people.seated[2]).await, Err(Class::NotFound));

    // Each ends when a test ends it, and both with their owner's place in
    // the home.
    rights.end_share(share);
    assert_eq!(entered(other).await, Err(Class::NotFound));
    rights.share(share, owner, [other]);
    rights.end_standing(standing);
    assert_eq!(held().await, Err(Class::Unauthenticated));
    rights.stand(standing, owner, kind);
    rights.deny(owner);
    assert_eq!(held().await, Err(Class::Unauthenticated));
    assert_eq!(entered(other).await, Err(Class::NotFound));

    // A body is signed unless a test said otherwise, and what verified it
    // names the standing and the very bytes.
    let presented = PresentedMac::new(vec![1, 2, 3]);
    let verify = |body: &'static [u8]| {
        let (custody, presented) = (sanctum.custody().clone(), presented.clone());
        async move {
            let scheme = MacScheme::HmacSha256;
            let verified = custody.verify(standing, scheme, body, &presented).await;
            verified
                .map(|it| (it.standing(), it.digest()))
                .map_err(|why| why.class)
        }
    };
    assert_eq!(verify(b"forged").await, Err(Class::Unauthenticated));
    assert_eq!(verify(b"unasked").await, Err(Class::Unavailable));
    assert_eq!(
        verify(b"signed").await,
        Ok((standing, Digest::of(b"signed")))
    );

    // A pull is allowed a credential, and a card is left, as in a home.
    let entry = prima::EntryId::mint(1, [5; 10]);
    let pairing: ChannelPairArgs = serde_json::from_value(pair()).unwrap();
    let Admittance { sanctum, call } =
        AllowGate::admit::<ChannelPair>(&testing::person(other), &pairing).await;
    let cards = sanctum.cards();
    let pulled = sanctum.store().write(Lane::Normal, move |tx| {
        cards.leave(tx, CardId::mint(1, [6; 10]))?;
        cards.registry(
            tx,
            &call,
            entry,
            &Placement::declared("authorization: Bearer {}"),
        )
    });
    let pulled: Allowed = pulled.await.unwrap();
    drop(pulled);
}
