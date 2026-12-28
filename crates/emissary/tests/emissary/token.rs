// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a chat does by the token it calls with, over HTTP and over a socket
//! of its own: what it is let to, what it is not, and when it is nobody.

use std::collections::BTreeSet;
use std::time::Duration;

use prima::testkit::contracts_json;
use prima::{CardId, Ingress, OpName, RestoreId, StandingId};
use sanctum::BegunBy;
use sanctum::cards::{LineKind, StorageAction};
use sanctum::testing::{archive, beneath, deny, follow_all, suspend_all};
use serde_json::{Value, json};

use crate::support::{
    Ask, BUILT, Heard, House, Kernel, OPERATIONS, ORIGIN, Reply, STREAMS, THREAD, WITHIN,
};

const HTTP: &str = "r:local.http:2.0.4";

fn why(reply: &Reply) -> (u16, String) {
    (reply.status, reply.why().1)
}

fn nobody() -> (u16, String) {
    (401, "not_signed_in".to_owned())
}

/// What the home says first to nobody.
fn no_session() -> Heard {
    Heard::Said(json!({ "t": "revoke", "reason": "no_session" }))
}

/// Arguments of `name`'s own, as the catalog's examples have some.
fn args(name: &str, kind: &str, cases: &str) -> Value {
    let family = name.split('.').next().unwrap();
    let file = contracts_json(&format!("generated/conformance/{family}.json"));
    let cases = file[kind][name][cases].as_array().unwrap();
    let accepted = cases.iter().find(|case| case["expect"] == "accepted");
    accepted.unwrap()["args"].clone()
}

/// A socket of whoever carries the chat `token` is of, once it is known.
async fn carries(house: &House, token: &str) -> Kernel {
    let (kernel, first) = Kernel::carries(house, token).await;
    let activation = house.sanctum.store().activation();
    // Its opening and nothing else: it has no session and shows nothing.
    let ready = json!({
        "t": "ready", "activation": activation,
        "catalog": BUILT.catalog, "release": BUILT.version,
    });
    assert_eq!(first, Heard::Said(ready));
    kernel
}

/// The open card `card` as `kernel` is shown it.
async fn shown(kernel: &mut Kernel, card: CardId) -> Value {
    let sub = json!({ "t": "sub", "id": 90, "stream": "system.cards", "args": {} });
    kernel.says(&sub).await;
    let shown = loop {
        let ev = kernel.hears().await;
        assert_eq!((&ev["t"], &ev["id"]), (&json!("ev"), &json!(90)), "{ev}");
        if ev["data"]["card"] == json!(card) {
            break ev["data"].clone();
        }
    };
    kernel.says(&json!({ "t": "unsub", "id": 90 })).await;
    assert_eq!(shown["state"], "open");
    shown
}

fn settle(shown: &Value, verdict: &str) -> Value {
    json!({ "card": shown["card"], "revision": shown["revision"], "verdict": verdict })
}

#[tokio::test]
async fn a_chat_reaches_its_persons_aqua_by_its_token_and_nothing_else() {
    let house = House::new();
    let cookie = house.alice().await;
    let (_, token) = house.chat(&cookie).await;
    let does = async |name: &str, args: Value| house.calls_by(&token, name, &args).await;
    let sent = does("message.send", json!({ "body": "Hi" })).await;
    assert_eq!(sent.json()["sent"]["thread"], THREAD);
    assert_eq!(*house.thread.sent.lock().unwrap(), ["Hi"]);
    let stopped = does("thread.stop", json!({ "thread": THREAD })).await;
    assert_eq!(stopped.json(), json!({ "idle": {} }));
    let mut kernel = carries(&house, &token).await;
    let card = house.asks_leave(&cookie, "wttr.in").await;
    let card = shown(&mut kernel, card).await;
    let denied = does("system.settle", settle(&card, "deny")).await;
    assert_eq!(denied.status, 200, "{denied:?}");

    // Whatever else there is, over either door: some of every family but the
    // two it calls into.
    let refused = "caller_not_allowed";
    let answered = [
        "card.act",
        "channel.create",
        "frame.open",
        "invitation.create",
        "run.start",
        "vault.put",
    ];
    let asked: Vec<&str> = OPERATIONS.iter().copied().chain(answered).collect();
    for name in &asked {
        let args = args(name, "operations", "calls");
        let reply = does(name, args.clone()).await;
        assert_eq!(why(&reply), (403, refused.to_owned()), "{name}");
        let ret = kernel.calls(1, name, args).await;
        assert_eq!(ret["refusal"]["reason"], refused, "{name}");
    }
    let family = |name: &str| name.split('.').next().unwrap().to_owned();
    let known = house.sanctum.gate().catalog().operations();
    let known: BTreeSet<_> = known.map(|decl| family(decl.name.as_str())).collect();
    let asked = asked.into_iter().chain(["message.send", "thread.stop"]);
    assert_eq!(asked.map(family).collect::<BTreeSet<_>>(), known);
    assert!(house.runs.started().is_empty());
}

#[tokio::test]
async fn a_chat_reads_its_thread_and_its_cards_and_no_other_stream() {
    let house = House::new();
    let cookie = house.alice().await;
    let (_, token) = house.chat(&cookie).await;
    let mut kernel = carries(&house, &token).await;
    for (id, name) in (10..).zip(STREAMS) {
        let args = args(name, "streams", "subjects");
        let sub = json!({ "t": "sub", "id": id, "stream": name, "args": args, "credit": 1 });
        kernel.says(&sub).await;
        let end = json!({ "t": "end", "id": id, "reason": "refused" });
        assert_eq!(kernel.hears().await, end, "{name}");
    }
    let sub = json!({
        "t": "sub", "id": 1, "stream": "thread.events",
        "args": { "thread": THREAD }, "credit": 1,
    });
    kernel.says(&sub).await;
    house.thread.aqua_says("Hello.");
    let ev = kernel.hears().await;
    assert_eq!((&ev["id"], &ev["seq"]), (&json!(1), &json!(1)));
    assert_eq!(ev["data"]["message"]["body"], "Hello.");
    let card = house.asks_leave(&cookie, "wttr.in").await;
    let card = shown(&mut kernel, card).await;
    assert_eq!(card["title"], "Send a request");

    // And calls over the same socket.
    let sent = kernel.calls(3, "message.send", json!({ "body": "Hi" }));
    assert_eq!(sent.await["ok"]["sent"]["seq"], 2);
}

/// Whoever carries a chat has opened no frame. Its person has one open, and
/// it is as little the chat's as one that never was.
#[tokio::test]
async fn a_chat_carries_no_frame() {
    let house = House::new();
    let cookie = house.alice().await;
    let (_, token) = house.chat(&cookie).await;
    let open = json!({ "entry": crate::support::WEATHER });
    let opened = house.calls(&cookie, "frame.open", &open).await.json();
    let frame = opened["opened"]["frame"].as_str().unwrap();
    let mut kernel = carries(&house, &token).await;
    for frame in [frame, "frm_01a09fee-045b-770b-b745-a62792bb8798"] {
        let says = |msg: Value| json!({ "t": "frame", "frame_id": frame, "msg": msg });
        let asks = says(json!({
            "t": "invoke", "id": 7, "ref": HTTP, "fn": "api#fetch", "args": {},
        }));
        kernel.says(&asks).await;
        let refused = says(json!({ "t": "result", "id": 7, "refusal": {
            "class": "not_found", "reason": "frame_not_found",
            "message": "There is no such frame.", "stage": "surface",
        } }));
        assert_eq!(kernel.hears().await, refused);
        kernel.says(&says(json!({ "t": "close" }))).await;
    }
    kernel.hears_nothing().await;
    assert!(house.runs.started().is_empty());
    // It is as open as it was.
    let page = opened["opened"]["path"].as_str().unwrap();
    let served = house.asks(Ingress::Loopback, Ask::get(page)).await;
    assert_eq!(served.status, 200);
}

#[tokio::test]
async fn whether_a_chat_may_allow_something_once_is_its_persons_to_say() {
    let house = House::new();
    let cookie = house.alice().await;
    let (channel, token) = house.chat(&cookie).await;
    house.begins_by(BegunBy::Standing(channel));
    let mut kernel = carries(&house, &token).await;
    let mut allows = async |allow_once: bool, host: &str| {
        let args = json!({ "channel": channel, "allow_once": allow_once });
        let kept = house.calls(&cookie, "channel.update", &args).await;
        assert_eq!(kept.json()["updated"]["allow_once"], allow_once);
        let card = house.asks_leave(&cookie, host).await;
        let card = shown(&mut kernel, card).await;
        // It is told what it may say, and held to it all the same.
        let may = card["verdicts"].as_array().unwrap();
        assert_eq!(may.contains(&json!("allow_once")), allow_once, "{card}");
        let once = settle(&card, "allow_once");
        house.calls_by(&token, "system.settle", &once).await
    };
    let refused = (403, "verdict_not_allowed_here".to_owned());
    assert_eq!(why(&allows(false, "one.example").await), refused);
    assert_eq!(allows(true, "two.example").await.status, 200);
    assert_eq!(why(&allows(false, "three.example").await), refused);
}

/// Whoever holds a chat's token can ask its person's Aqua for something, and
/// could say yes to it as well. What cannot be taken back they may say no to
/// alone, also where the chat may allow other things once.
#[tokio::test]
async fn what_is_asked_each_time_is_allowed_by_no_chat_and_denied_by_any() {
    let house = House::new();
    let cookie = house.alice().await;
    let (channel, token) = house.chat(&cookie).await;
    let may = json!({ "channel": channel, "allow_once": true });
    let kept = house.calls(&cookie, "channel.update", &may).await;
    assert_eq!(kept.json()["updated"]["allow_once"], true);
    house.begins_by(BegunBy::Standing(channel));
    let mut chat = carries(&house, &token).await;
    let mut person = Kernel::ready(&house, &cookie).await;
    let operation = |name: &'static str, on: &str| LineKind::Operation {
        operation: OpName::declared(name),
        on: on.to_owned(),
        entry: None,
        registry: None,
    };
    let refused = (403, "verdict_not_allowed_here".to_owned());
    for kind in [
        LineKind::Storage {
            path: "data/notes/a.md".to_owned(),
            action: StorageAction::Delete,
            declared: "data/notes/".to_owned(),
        },
        operation("entry.remove", "r:local.weather"),
        operation("entry.publish", "r:local.weather"),
        operation(
            "schedule.delete",
            "std_01a09fee-07cc-791f-a598-e7f90608c9e2",
        ),
    ] {
        let asked = format!("{kind:?}");
        let card = house.turn_asks(&cookie, kind).await;
        let theirs = shown(&mut chat, card).await;
        assert_eq!(theirs["verdicts"], json!(["deny"]), "{asked}");
        for verdict in ["allow_once", "allow_always"] {
            let says = settle(&theirs, verdict);
            let said = house.calls_by(&token, "system.settle", &says).await;
            assert_eq!(why(&said), refused, "{asked}, {verdict}");
            let said = chat.calls(1, "system.settle", says).await;
            assert_eq!(said["refusal"]["reason"], refused.1, "{asked}, {verdict}");
        }
        // It waits for its person, who may.
        let theirs = shown(&mut person, card).await;
        assert_eq!(theirs["verdicts"], json!(["deny", "allow_once"]), "{asked}");
        let denies = settle(&theirs, "deny");
        let denied = house.calls_by(&token, "system.settle", &denies).await;
        assert_eq!(denied.status, 200, "{asked}: {denied:?}");
    }
    // What could be allowed for good it still allows once.
    let card = house.asks_leave(&cookie, "wttr.in").await;
    let once = settle(&shown(&mut chat, card).await, "allow_once");
    let allowed = house.calls_by(&token, "system.settle", &once).await;
    assert_eq!(allowed.status, 200);
}

#[tokio::test]
async fn a_token_is_looked_at_alone_and_needs_no_page() {
    let house = House::new();
    let cookie = house.alice().await;
    let (channel, token) = house.chat(&cookie).await;
    let ours = |ask: Ask| house.asks(Ingress::Loopback, ask);
    let hi = || Ask::post("/api/v2/call/message.send", &json!({ "body": "Hi" }));
    let update = json!({ "channel": channel, "allow_once": true });
    let update = || Ask::post("/api/v2/call/channel.update", &update);
    let beside = |ask: Ask| ask.header("cookie", &cookie).header("origin", ORIGIN);
    // What the session alone may do.
    assert_eq!(ours(beside(update())).await.status, 200);

    for ask in [hi(), hi().header("origin", ORIGIN), beside(hi())] {
        assert_eq!(ours(ask.bearer(&token)).await.status, 200);
        let elsewhere = hi().header("origin", "http://evil.example");
        let refused = ours(elsewhere.bearer(&token)).await;
        assert_eq!(why(&refused), (403, "another_origin".to_owned()));
    }
    // The cookie lends the token no right, and a token that is none does not
    // fall back to it.
    let refused = ours(beside(update()).bearer(&token)).await;
    assert_eq!(why(&refused), (403, "caller_not_allowed".to_owned()));
    let refused = ours(beside(hi()).bearer("sk-1")).await;
    assert_eq!(why(&refused), nobody());

    // Over a socket it is the same.
    let asks = || beside(Kernel::asks());
    let mut kernel = Kernel::opens(&house, Ingress::Loopback, asks().bearer(&token))
        .await
        .unwrap();
    kernel.says(&json!({ "t": "hello", "v": 1 })).await;
    let ready = kernel.hears().await;
    assert_eq!((&ready["t"], ready.get("app")), (&json!("ready"), None));
    let refused = kernel.calls(1, "vault.list", json!({})).await;
    assert_eq!(refused["refusal"]["reason"], "caller_not_allowed");
    let elsewhere = Kernel::asks()
        .header("origin", "http://evil.example")
        .bearer(&token);
    let refused = Kernel::opens(&house, Ingress::Loopback, elsewhere).await;
    let refused = refused.map(drop).unwrap_err();
    assert_eq!(why(&refused), (403, "another_origin".to_owned()));
}

type Ends = for<'h> fn(&'h House, &'h str, StandingId) -> prima::task::BoxFuture<'h, ()>;

/// Each way a chat acts no more, by the operations its person has for it and
/// by what else takes their place away.
const ENDS: [(&str, Ends); 5] = [
    ("paused", |house, cookie, channel| {
        Box::pin(async move {
            let args = json!({ "channel": channel, "paused": true });
            let paused = house.calls(cookie, "channel.update", &args).await;
            assert_eq!(paused.json()["updated"]["paused"], true);
        })
    }),
    ("revoked", |house, cookie, channel| {
        Box::pin(async move {
            let args = json!({ "channel": channel });
            let revoked = house.calls(cookie, "channel.revoke", &args).await;
            assert_eq!(revoked.status, 200);
        })
    }),
    ("restored", |house, cookie, _| {
        Box::pin(async move {
            suspend_all(&house.sanctum, house.person(cookie).await, "restore").await;
        })
    }),
    ("archived", |house, cookie, _| {
        Box::pin(async move {
            archive(&house.sanctum, house.person(cookie).await).await;
        })
    }),
    ("denied", |house, cookie, _| {
        Box::pin(async move {
            deny(&house.sanctum, house.person(cookie).await).await;
        })
    }),
];

#[tokio::test]
async fn a_chat_that_acts_no_more_is_nobody_at_once_and_its_socket_ends() {
    for (how, ends) in ENDS {
        let house = House::new();
        let cookie = house.alice().await;
        let (channel, token) = house.chat(&cookie).await;
        let mut kernel = carries(&house, &token).await;
        let sub = json!({
            "t": "sub", "id": 1, "stream": "thread.events",
            "args": { "thread": THREAD }, "credit": 9,
        });
        kernel.says(&sub).await;
        house.thread.aqua_says("one");
        assert_eq!(kernel.hears().await["seq"], 1, "{how}");

        ends(&house, &cookie, channel).await;
        house.thread.aqua_says("two");
        let hi = json!({ "body": "Hi" });
        let refused = house.calls_by(&token, "message.send", &hi).await;
        assert_eq!(why(&refused), nobody(), "{how}");
        // The stream may be said to have ended first, and nothing else is.
        let mut last = kernel.next().await;
        if last == Heard::Said(json!({ "t": "end", "id": 1, "reason": "revoked" })) {
            last = kernel.next().await;
        }
        let told = json!({ "t": "revoke", "reason": "ended" });
        assert_eq!(last, Heard::Said(told), "{how}");
        assert_eq!(kernel.next().await, Heard::Closed(Some(1000)), "{how}");
        let (mut kernel, first) = Kernel::carries(&house, &token).await;
        assert_eq!(first, no_session(), "{how}");
        assert_eq!(kernel.next().await, Heard::Closed(Some(1000)), "{how}");
        assert!(house.thread.sent.lock().unwrap().is_empty(), "{how}");
    }
}

#[tokio::test]
async fn a_chat_that_is_paused_goes_on_once_its_person_has_it_and_no_other_ends_with_it() {
    let house = House::new();
    let cookie = house.alice().await;
    let (channel, token) = house.chat(&cookie).await;
    let (_, other) = house.chat(&cookie).await;
    let mut kept = carries(&house, &other).await;
    let mut person = Kernel::ready(&house, &cookie).await;
    let hi = json!({ "body": "Hi" });
    for paused in [true, false] {
        let args = json!({ "channel": channel, "paused": paused });
        let updated = house.calls(&cookie, "channel.update", &args).await;
        assert_eq!(updated.status, 200);
        let status = if paused { 401 } else { 200 };
        let sent = house.calls_by(&token, "message.send", &hi).await;
        assert_eq!(sent.status, status);
    }
    carries(&house, &token).await;
    for kernel in [&mut kept, &mut person] {
        let sent = kernel.calls(1, "message.send", hi.clone()).await;
        assert!(sent["ok"]["sent"].is_object());
    }
}

/// A home that was put back from a snapshot has every chat suspended before
/// it opens: nobody holds a socket of the opening before.
#[tokio::test]
async fn no_token_is_a_chats_in_a_home_that_was_restored() {
    let house = House::new();
    let cookie = house.alice().await;
    let (_, token) = house.chat(&cookie).await;
    let declared = RestoreId::mint(3, [7; 10]);
    arca::testkit::declare_restore(house.sanctum.store(), declared);
    beneath(&house.sanctum).restore(declared).await.unwrap();
    let hi = json!({ "body": "Hi" });
    let refused = house.calls_by(&token, "message.send", &hi).await;
    assert_eq!(why(&refused), nobody());
    assert_eq!(Kernel::carries(&house, &token).await.1, no_session());
}

/// While its person's account cannot be read for too long, whoever is
/// reached from outside waits. Nothing of theirs has ended: it goes on as it
/// was once the account is read again.
#[tokio::test]
async fn a_chat_whose_persons_account_is_long_unread_is_nobody_until_it_is_read() {
    let house = House::new();
    let cookie = house.alice().await;
    let (_, token) = house.chat(&cookie).await;
    let mut kernel = carries(&house, &token).await;
    let hi = json!({ "body": "Hi" });
    house.directory.reachable(false);
    house.clock.advance_ms(24 * 60 * 60 * 1_000);
    follow_all(&house.sanctum).await;

    let refused = house.calls_by(&token, "message.send", &hi).await;
    assert_eq!(why(&refused), nobody());
    assert_eq!(Kernel::carries(&house, &token).await.1, no_session());
    // One that was open says what it waits for, of each call.
    let waits = kernel.calls(1, "message.send", hi.clone()).await;
    assert_eq!(waits["refusal"]["reason"], "directory_unread");
    // Whoever is on the home's own machine alone goes on.
    let sent = house.calls(&cookie, "message.send", &hi).await;
    assert_eq!(sent.status, 200);

    house.directory.reachable(true);
    follow_all(&house.sanctum).await;
    let sent = house.calls_by(&token, "message.send", &hi).await;
    assert_eq!(sent.status, 200);
    let sent = kernel.calls(2, "message.send", hi).await;
    assert!(sent["ok"]["sent"].is_object());
}

#[tokio::test]
async fn whoever_tries_too_many_tokens_is_told_so_and_nobody_elsewhere_is() {
    let house = House::new();
    let cookie = house.alice().await;
    let (_, token) = house.chat(&cookie).await;
    let hi = json!({ "body": "Hi" });
    // From behind the hosting daemon, which says where each request is from.
    let from = |address: &'static str, token: &str| {
        let ask = Ask::post("/api/v2/call/message.send", &hi);
        let ask = ask.host("home.example").header("x-forwarded-for", address);
        house.asks(Ingress::HomeSocket, ask.bearer(token))
    };
    let opens = async |address: &str, token: &str| {
        let ask = Kernel::asks().host("home.example").bearer(token);
        let ask = ask.header("x-forwarded-for", address);
        let opened = Kernel::opens(&house, Ingress::HomeSocket, ask).await;
        let mut kernel = opened.unwrap();
        kernel.says(&json!({ "t": "hello", "v": 1 })).await;
        kernel.next().await
    };
    // Each is counted, by whichever door it was tried.
    let (here, there) = ("203.0.113.9", "203.0.113.10");
    for n in 0..10 {
        assert_eq!(why(&from(here, &format!("sk-{n}")).await), nobody());
        assert_eq!(opens(here, &format!("sk-{n}")).await, no_session());
    }
    let too_often = (429, "rate_limited".to_owned());
    for token in ["sk-1", &token] {
        assert_eq!(why(&from(here, token).await), too_often);
        // It is told to come back, and not that it is nobody.
        assert_eq!(opens(here, token).await, Heard::Closed(Some(1013)));
    }
    assert_eq!(from(there, &token).await.status, 200);
    assert_eq!(why(&from(there, "sk-1").await), nobody());
    // Whoever has a session there is not asked for a token.
    let sent = house.calls(&cookie, "message.send", &hi).await;
    assert_eq!(sent.status, 200);

    house.clock.advance_ms(60_000);
    assert_eq!(from(here, &token).await.status, 200);
}

#[tokio::test]
async fn a_chat_has_so_many_sockets_beside_every_other_and_its_persons_own() {
    let house = House::new();
    let cookie = house.alice().await;
    let ((_, token), (_, other)) = (house.chat(&cookie).await, house.chat(&cookie).await);
    let mut held = Vec::new();
    for _ in 0..8 {
        held.push(carries(&house, &token).await);
    }
    let one_more = async || Kernel::carries(&house, &token).await.1;
    assert_eq!(one_more().await, Heard::Closed(Some(1013)));
    carries(&house, &other).await;
    Kernel::ready(&house, &cookie).await;
    // One that is gone leaves its place.
    drop(held.pop());
    let let_in = async {
        while matches!(one_more().await, Heard::Closed(_)) {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    };
    tokio::time::timeout(WITHIN, let_in).await.unwrap();
}
