// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Aqua's six families, held to their catalog files at the Gate: every
//! generated example is read or refused as it says, for a caller on every
//! plane its operation is offered on; and every operation is let through or
//! refused for every kind of caller as `contracts/authority.json` and its
//! own declaration say.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

use aqua::ops::{
    CrewInspect, CrewList, CrewMakeAqua, CrewSet, MessageAttachment, MessageSend, MessageSendArgs,
    NoteAdd, NoteList, NoteRemove, ThreadChanges, ThreadCreate, ThreadEvents, ThreadList,
    ThreadSeen, ThreadStop, ThreadUnread, ThreadUpdate, TileAct, TileList, TileOpenLink,
    TilesChanges,
};
use arca::AthanorRead;
use prima::op::{Bounded, CallerClass, Effect, Reduces, ScopeClass, TurnCard};
use prima::testkit::contracts_json;
use prima::{
    Catalog, Class, EntryId, GateRejection, Generation, Ingress, OpDecl, Operation, PersonId,
    Plane, Refusal, RunId, Secret, Stage, Stream, TurnId,
};
use sanctum::authority::{CallerKind, StandingKind, tables};
use sanctum::testing::{
    AllowGate, Directory, LiveGate, Made, Parts, alice, channel, people, person, stands,
};
use sanctum::{
    Caller, Execution, ExecutionFences, RawCall, RawSubject, RunClaim, Sanctum, TurnClaim,
};
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::value::{RawValue, to_raw_value};
use serde_json::{Value, json};

const FAMILIES: [&str; 6] = ["tile", "tiles", "crew", "message", "note", "thread"];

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

/// The examples of `name`, an operation or a stream of its family's file.
fn examples(name: &str, kind: &str) -> &'static Value {
    let family = name.split_once('.').unwrap().0;
    let file = contracts_json(&format!("generated/conformance/{family}.json"));
    let found = &file[kind][name];
    assert!(found.is_object(), "{name} has no examples");
    found
}

/// Fails unless each size of what is declared is read and written the same.
fn written<T: DeserializeOwned + Serialize>(name: &str, sizes: &Value) {
    for size in ["least", "most"] {
        let declared = spelled(&sizes[size]);
        let read: T = serde_json::from_value(declared.clone())
            .unwrap_or_else(|why| panic!("{name} at its {size}: {why}"));
        assert_eq!(serde_json::to_value(read).unwrap(), declared, "{name}");
    }
}

fn held(name: &str, case: &Value, read: Result<(), GateRejection>) {
    let why = &case["why"];
    match (case["expect"].as_str().unwrap(), read) {
        ("accepted", Ok(())) => {}
        // Read, and refused its place: nobody of a test's home sits in the
        // shared thread an example names.
        ("accepted", Err(no)) if (no.class(), no.stage()) == (Class::NotFound, Stage::Where) => {}
        ("refused", Err(no)) => {
            let met = (no.class(), no.stage());
            assert_eq!(
                met,
                (Class::InvalidArgument, Stage::Shaped),
                "{name}: {why}"
            );
        }
        (expected, read) => panic!("{name}: {why}: expected {expected}, got {read:?}"),
    }
}

/// What each kind of caller is told of an operation or a stream that reads.
fn expected(kind: CallerKind, planes: &[Plane], class: CallerClass) -> Option<(Class, Stage)> {
    let plane = tables().plane(kind).unwrap();
    if !planes.contains(&plane) {
        Some((Class::NotFound, Stage::Known))
    } else if tables().admits(kind, class) {
        None
    } else if kind == CallerKind::Anonymous {
        Some((Class::Unauthenticated, Stage::Who))
    } else {
        Some((Class::Forbidden, Stage::Who))
    }
}

/// Two homes: one that lets everybody in, for what a call may say, and one
/// that decides by its own rows, for who may say it.
struct Homes {
    open: Sanctum,
    open_callers: Vec<Caller>,
    live: Sanctum,
    live_callers: Vec<(CallerKind, Caller)>,
    /// Each name, and how many examples were made of it.
    made: BTreeMap<String, usize>,
}

/// Every run and every turn is under way.
struct UnderWay;

impl ExecutionFences for UnderWay {
    fn holds(&self, _: &AthanorRead<'_, '_>, _: Execution) -> Result<bool, Refusal> {
        Ok(true)
    }
}

/// A run and a turn of `somebody`.
fn working(somebody: PersonId) -> [Caller; 2] {
    let (run, turn) = (RunId::mint(1, [1; 10]), TurnId::mint(1, [1; 10]));
    let first = Generation::FIRST;
    [
        Caller::Run(RunClaim::new(run, first, somebody, None)),
        Caller::Turn(TurnClaim::new(turn, first, somebody, None)),
    ]
}

fn parts() -> Parts {
    let parts = Parts {
        catalog: aqua::ops::declare(Catalog::default()),
        fences: Arc::new(UnderWay),
        directory: Arc::new(Directory::holding(&[&alice()])),
        ..Parts::default()
    };
    parts.with_domains(&[compendium::DOMAIN, opus::DOMAIN, aqua::DOMAIN])
}

impl Homes {
    async fn new() -> Self {
        const ORIGIN: &str = "https://home.example";
        let somebody = people().seated[0];
        let [run, turn] = working(somebody);
        let open_callers = vec![person(somebody), run, turn];

        let sanctum = LiveGate.sanctum(parts());
        let people = sanctum.people();
        let alice = alice();
        let session = sanctum::testing::signs_in(&sanctum, &alice, ORIGIN);
        let session = session.await.unwrap();
        let me = people.session(&session.token, ORIGIN, Ingress::Loopback);
        let me: Caller = me.await.unwrap().into();
        let [run, turn] = working(me.person().unwrap());
        let live_callers = vec![
            (CallerKind::Anonymous, Caller::Anonymous(Ingress::Loopback)),
            (CallerKind::Session, me),
            (CallerKind::Run, run),
            (CallerKind::Turn, turn),
        ];
        Self {
            open: AllowGate::default().sanctum(parts()),
            open_callers,
            live: sanctum,
            live_callers,
            made: BTreeMap::new(),
        }
    }

    async fn operation<O: Operation<Answer: DeserializeOwned + Serialize>>(&mut self) {
        let (name, decl) = (O::NAME.to_string(), O::DECL);
        let examples = examples(&name, "operations");
        let calls = examples["calls"].as_array().unwrap();
        let offered = self.open_callers.iter();
        for caller in offered.filter(|it| decl.planes.contains(&it.plane())) {
            for case in calls {
                let call = RawCall::new(raw(&case["args"]));
                let admitted = self.open.gate().admit::<O>(caller, call).await;
                held(&name, case, admitted.map(drop));
            }
        }
        for (case, sizes) in examples["answers"].as_object().unwrap() {
            written::<O::Answer>(&format!("{name}: {case}"), sizes);
        }
        for (kind, caller) in &self.live_callers {
            let call = RawCall::new(raw(&calls[0]["args"]));
            let admitted = self.live.gate().admit::<O>(caller, call).await;
            let refused = admitted.err().map(|why| (why.class(), why.stage()));
            assert_eq!(
                refused,
                expected(*kind, decl.planes, decl.caller),
                "{name}: {kind:?}"
            );
        }
        self.made.insert(name, calls.len());
    }

    async fn stream<S: Stream<Item: DeserializeOwned + Serialize>>(&mut self) {
        let (name, decl) = (S::NAME.to_string(), S::DECL);
        let examples = examples(&name, "streams");
        let subjects = examples["subjects"].as_array().unwrap();
        let offered = self.open_callers.iter();
        for caller in offered.filter(|it| decl.planes.contains(&it.plane())) {
            for case in subjects {
                let subject = RawSubject(raw(&case["args"]));
                let opened = self.open.gate().open::<S>(caller, subject).await;
                held(&name, case, opened.map(drop).map_err(GateRejection::from));
            }
        }
        written::<S::Item>(&name, &examples["items"]);
        for (kind, caller) in &self.live_callers {
            let subject = RawSubject(raw(&subjects[0]["args"]));
            let opened = self.live.gate().open::<S>(caller, subject).await;
            let refused = opened.err().map(|why| (why.class, why.stage));
            assert_eq!(
                refused,
                expected(*kind, decl.planes, decl.caller),
                "{name}: {kind:?}"
            );
        }
        self.made.insert(name, subjects.len());
    }
}

#[tokio::test]
async fn every_example_of_the_six_families_is_met_as_it_says_by_every_caller() {
    let mut homes = Homes::new().await;
    homes.operation::<ThreadList>().await;
    homes.operation::<ThreadCreate>().await;
    homes.operation::<ThreadUpdate>().await;
    homes.operation::<ThreadStop>().await;
    homes.operation::<ThreadUnread>().await;
    homes.operation::<ThreadSeen>().await;
    homes.operation::<MessageAttachment>().await;
    homes.operation::<MessageSend>().await;
    homes.operation::<CrewList>().await;
    homes.operation::<CrewInspect>().await;
    homes.operation::<CrewMakeAqua>().await;
    homes.operation::<CrewSet>().await;
    homes.operation::<NoteAdd>().await;
    homes.operation::<NoteList>().await;
    homes.operation::<NoteRemove>().await;
    homes.operation::<TileAct>().await;
    homes.operation::<TileList>().await;
    homes.operation::<TileOpenLink>().await;
    homes.stream::<TilesChanges>().await;
    homes.stream::<ThreadChanges>().await;
    homes.stream::<ThreadEvents>().await;

    // And there is no other.
    let catalog = aqua::ops::declare(Catalog::default());
    let declared = catalog
        .operations()
        .map(|decl| decl.name.to_string())
        .chain(catalog.streams().map(|decl| decl.name.to_string()));
    let declared: BTreeSet<String> = declared.collect();
    assert_eq!(
        homes.made.keys().cloned().collect::<BTreeSet<_>>(),
        declared
    );
    let examples = FAMILIES.map(|family| {
        let file = contracts_json(&format!("generated/conformance/{family}.json"));
        let named = |kind: &str| file[kind].as_object().map_or(0, serde_json::Map::len);
        named("operations") + named("streams")
    });
    assert_eq!(examples.iter().sum::<usize>(), declared.len());
}

/// What `/new`, `/threads` and `/crew` would do is a person's own, in CYFR:
/// neither a chat they paired nor whoever holds a chat's token is let to,
/// however it is asked, and nothing comes of asking.
#[tokio::test]
async fn no_chat_makes_a_thread_or_lists_threads_or_the_crew() {
    const ORIGIN: &str = "https://home.example";
    let sanctum = LiveGate.sanctum(parts());
    let (alice, people) = (alice(), sanctum.people());
    let session = sanctum::testing::signs_in(&sanctum, &alice, ORIGIN);
    let session = session.await.unwrap();
    let me = people.session(&session.token, ORIGIN, Ingress::Loopback);
    let me: Caller = me.await.unwrap().into();
    let mine = me.person().unwrap();
    let chat = async |number, by_token| {
        let made = Made {
            number,
            kind: StandingKind::Channel,
            by_token,
            suspended: None,
            revoked: false,
        };
        stands(&sanctum, mine, EntryId::mint(1, [1; 10]), made).await
    };
    let paired = channel(chat(1, false).await, mine);
    // The other is found by its token, as a bridge that is no part of this
    // home presents one.
    let token = Secret::new(chat(2, true).await.to_string());
    let by_token = sanctum.channels().token(&token, Ingress::Loopback).await;

    let kinds = [
        ("a paired chat", paired),
        ("a chat's token", by_token.unwrap()),
    ];
    for (kind, caller) in kinds {
        assert_eq!(caller.person(), Some(mine), "{kind}");
        let gate = sanctum.gate();
        macro_rules! is_refused {
            ($op:ty, $args:expr) => {
                let call = RawCall::new(raw(&$args));
                let admitted = gate.admit::<$op>(&caller, call).await;
                let refused = admitted.map(drop).unwrap_err();
                let met = (refused.class(), refused.stage());
                assert_eq!(met, (Class::Forbidden, Stage::Who), "{kind}");
            };
        }
        is_refused!(ThreadCreate, json!({ "title": "Garden plans" }));
        is_refused!(ThreadList, json!({}));
        is_refused!(CrewList, json!({}));
        // Each is let to what a chat is for, so it is the operation that is
        // refused, and not the chat.
        let says = RawCall::new(raw(&json!({ "body": "Hi" })));
        let says = gate.admit::<MessageSend>(&caller, says).await;
        assert!(says.is_ok(), "{kind}");
    }
    // And its person, who may, is.
    let gate = sanctum.gate();
    let listed = gate.admit::<ThreadList>(&me, RawCall::new(raw(&json!({}))));
    assert!(listed.await.is_ok());
}

/// aqua.md §3.2: how many there are, whose they are, what a chat may call,
/// and what a turn does of them unasked.
#[test]
fn the_six_families_keep_to_their_ceiling_and_to_what_a_turn_and_a_chat_may_call() {
    let catalog = aqua::ops::declare(Catalog::default());
    let operations: Vec<_> = catalog.operations().collect();
    assert_eq!(operations.len(), 18);
    let named = |picked: &dyn Fn(&OpDecl) -> bool| -> BTreeSet<String> {
        let picked = operations.iter().filter(|decl| picked(decl));
        picked.map(|decl| decl.name.to_string()).collect()
    };
    let these = |names: &[&str]| -> BTreeSet<String> {
        names.iter().map(|name| (*name).to_owned()).collect()
    };
    for decl in &operations {
        let name = decl.name.to_string();
        let family = name.split_once('.').unwrap().0;
        assert!(FAMILIES.contains(&family), "{name}");
        assert_eq!(decl.owner, "aqua", "{name}");
        // Each is a person's own: none administers the home, none is the
        // kernel's alone, and none is signed.
        assert_ne!(decl.scope, ScopeClass::Home, "{name}");
        assert!(!decl.kernel_only, "{name}");
        assert!(decl.fresh.is_none(), "{name}");
        // No run is offered any, and none reaches out of the home.
        assert!(!decl.planes.contains(&Plane::Run), "{name}");
        assert_ne!(decl.effect, Effect::External, "{name}");
        // Whether its person is asked is said of each a turn is offered, and
        // of no other. None of these asks: a turn reads, and keeps a note.
        let of_a_turn = decl.planes.contains(&Plane::Turn);
        let asks = of_a_turn.then_some(TurnCard::None);
        assert_eq!(decl.turn_card, asks, "{name}");
        // A chat calls what its ceiling names, and nothing else here.
        let by_chat = tables().may_call(StandingKind::Channel, decl);
        assert_eq!(by_chat, decl.caller == CallerClass::Any, "{name}");
    }
    assert_eq!(
        named(&|decl| decl.caller == CallerClass::Any),
        these(&["message.send", "thread.stop"])
    );
    assert_eq!(
        named(&|decl| decl.planes.contains(&Plane::Turn)),
        these(&[
            "tile.list",
            "crew.list",
            "note.add",
            "note.list",
            "thread.list"
        ])
    );
    // What reaches a thread that may be shared goes by the caller's seat.
    assert_eq!(
        named(&|decl| decl.scope == ScopeClass::Thread),
        these(&[
            "tile.act",
            "tile.list",
            "tile.open_link",
            "message.attachment",
            "message.send",
            "thread.seen"
        ])
    );
    assert_eq!(
        named(&|decl| decl.effect == Effect::Destructive),
        these(&["note.remove"])
    );
    // What only takes away is let through though the disk is nearly full.
    assert_eq!(
        named(&|decl| decl.reduces_authority != Reduces::No),
        these(&["thread.stop"])
    );
}

/// What does not fit a frame of `/sync` goes whole in the body of one call,
/// and that spans 1 MiB at most. A message is bounded by its characters and a
/// call by its bytes: with all that may be attached to it the longest body
/// fits where a character is one byte, and where each is four it is within
/// every bound of its own and over the call's. That one is refused whole, as
/// Emissary's test of a call's bytes shows, and a shorter body fits.
#[test]
fn the_largest_message_fits_the_body_of_one_call_by_its_bytes_and_not_its_characters() {
    const CALL_BYTES: usize = 1024 * 1024;
    const FRAME_BYTES: usize = 256 * 1024;
    let calls = examples("message.send", "operations")["calls"].as_array();
    let mut calls = calls.unwrap().iter();
    let most = calls.find(|call| call["why"] == "every argument at its most");
    let most = raw(&most.unwrap()["args"]);
    let args: MessageSendArgs = serde_json::from_str(most.get()).unwrap();
    assert!(args.check().is_ok());
    let files = args.attachments.unwrap();
    let sizes = files.iter().map(|file| file.base64.len());
    assert_eq!(sizes.collect::<Vec<_>>(), [458_752; 2]);
    assert_eq!(args.body.len(), 32_768);
    let bytes = most.get().len();
    assert!(FRAME_BYTES < bytes && bytes <= CALL_BYTES, "{bytes}");

    // The same with every text of as many characters, and each of four bytes.
    const WIDE: &str = "\u{1f30a}";
    let files = files.iter().map(|file| {
        let [name, media_type] = [&file.name, &file.media_type].map(|it| WIDE.repeat(it.len()));
        json!({ "name": name, "media_type": media_type, "base64": file.base64 })
    });
    let files = Value::Array(files.collect());
    let sent = |characters: usize| {
        let body = WIDE.repeat(characters);
        let sent = raw(&json!({ "body": body, "attachments": files }));
        let args: MessageSendArgs = serde_json::from_str(sent.get()).unwrap();
        assert!(args.check().is_ok());
        sent.get().len()
    };
    let longest = args.body.len();
    assert!(sent(longest) > CALL_BYTES);
    let fits = (CALL_BYTES - sent(1)) / WIDE.len() + 1;
    assert!(fits < longest && sent(fits) <= CALL_BYTES && sent(fits + 1) > CALL_BYTES);
}
