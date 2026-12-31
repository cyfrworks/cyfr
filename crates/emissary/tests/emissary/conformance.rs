// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! One call is one call by whichever door it comes in. Every example the
//! catalog has of an operation a test's home dispatches is made over HTTP
//! and over a socket, by a session and by a chat's token, in two homes that
//! were told the same things before: what it comes to is the same answer or
//! the same refusal, and over HTTP the status its class has.

use prima::Class;
use prima::testkit::contracts_json;
use serde_json::{Value, json};

use crate::support::{Ask, Heard, House, Kernel, OPERATIONS, ORIGIN, THREAD, WITHIN};

/// What a test's home answers itself, in the order it is asked. A session
/// that is locked or ended is asked for nothing after, so those come last.
const ANSWERED: [&str; 15] = [
    "channel.create",
    "channel.pair",
    "channel.revoke",
    "channel.update",
    "invitation.create",
    "message.send",
    "pairing.settle",
    "run.start",
    "system.settle",
    "thread.stop",
    "vault.intake",
    "vault.put",
    "session.unlock",
    "session.lock",
    "session.end",
];

/// The most of a call's arguments that both doors take: a socket's frame is
/// the smaller of the two, and has the rest of the call in it too.
const MOST: usize = 200 * 1024;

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

/// The catalog's examples of `name`'s calls, each with whether its
/// arguments are its own.
fn examples(name: &str) -> Vec<(Value, bool)> {
    let family = name.split_once('.').unwrap().0;
    let file = contracts_json(&format!("generated/conformance/{family}.json"));
    let Some(cases) = file["operations"][name]["calls"].as_array() else {
        // What a test declares for itself has no file: its own examples.
        return vec![
            (json!({ "thread": THREAD, "body": "Hi" }), true),
            (json!({ "body": "Hi" }), true),
            (json!({ "thread": THREAD }), true),
            (json!({ "thread": THREAD, "x_unknown": 1 }), false),
            (json!({}), false),
            (json!({ "thread": 1, "body": 2 }), false),
        ];
    };
    let read = |case: &Value| (spelled(&case["args"]), case["expect"] == "accepted");
    cases.iter().map(read).collect()
}

/// What a call came to.
#[derive(Debug, Clone, PartialEq)]
enum Came {
    Answered(Value),
    Refused(Value),
}

/// `text` with every id in it left as its kind alone: what follows a kind
/// is as long as the shortest id there is, or longer.
fn kinds(text: &str) -> String {
    let (mut kinds, mut rest) = (String::new(), text);
    while let Some(first) = rest.chars().next() {
        let minted = |it: &u8| it.is_ascii_hexdigit() || *it == b'-';
        let id = rest.bytes().skip(1).take_while(minted).count();
        let id = Some(id).filter(|id| first == '_' && *id >= 32);
        kinds.push(first);
        rest = &rest[id.map_or(first.len_utf8(), |id| 1 + id)..];
    }
    kinds
}

/// A value with whatever a home mints anew each time left out: an id is of
/// its kind and no more, and a secret is one.
fn settled(value: &Value, member: &str) -> Value {
    const MINTED: [&str; 3] = ["code", "token", "request"];
    match value {
        Value::String(_) if MINTED.contains(&member) => json!("minted"),
        Value::String(text) => kinds(text).into(),
        Value::Array(items) => items.iter().map(|item| settled(item, member)).collect(),
        Value::Object(members) => {
            let member = |(name, value): (&String, &Value)| (name.clone(), settled(value, name));
            members.iter().map(member).collect()
        }
        _ => value.clone(),
    }
}

/// A home with whoever calls into it: a session's page, or what carries a
/// chat by its token.
struct Door {
    house: House,
    cookie: String,
    token: Option<String>,
    kernel: Kernel,
    calls: u64,
}

impl Door {
    async fn of(chat: bool) -> Self {
        let house = House::new();
        let cookie = house.alice().await;
        let token = match chat {
            true => Some(house.chat(&cookie).await.1),
            false => None,
        };
        // A session is let through to what nobody answers, and a chat to
        // nothing of it.
        if !chat {
            house.reaches();
        }
        let kernel = match &token {
            Some(token) => Kernel::carries(&house, token).await.0,
            None => Kernel::ready(&house, &cookie).await,
        };
        Self {
            house,
            cookie,
            token,
            kernel,
            calls: 0,
        }
    }

    /// `args`, which an example has it `accepted` with, about the caller's own
    /// session where they end one: each home has another. What is to be
    /// refused is asked for as it is written.
    async fn own(&self, name: &str, args: &Value, accepted: bool) -> Value {
        match name == "session.end" && accepted && self.token.is_none() {
            true => self.house.ends(&self.cookie).await,
            false => args.clone(),
        }
    }

    async fn by_http(&mut self, name: &str, args: &Value, key: &str) -> Came {
        let ask = Ask::post(&format!("/api/v2/call/{name}"), args);
        let ask = ask.header("idempotency-key", key);
        let ask = match &self.token {
            Some(token) => ask.bearer(token),
            None => ask.header("origin", ORIGIN).header("cookie", &self.cookie),
        };
        let reply = self.house.asks(prima::Ingress::Loopback, ask).await;
        let said = reply.json();
        if reply.status == 200 {
            return Came::Answered(said);
        }
        let class: Class = serde_json::from_value(said["class"].clone()).unwrap();
        assert_eq!(reply.status, class.http_status(), "{name}: {said}");
        Came::Refused(said)
    }

    async fn by_socket(&mut self, name: &str, args: &Value, key: &str) -> Came {
        self.calls += 1;
        let call = json!({
            "t": "call", "id": self.calls, "op": name, "args": args, "idem": key,
        });
        self.kernel.says(&call).await;
        let ret = self.kernel.hears().await;
        assert_eq!((&ret["t"], &ret["id"]), (&json!("ret"), &json!(self.calls)));
        match (ret.get("ok"), ret.get("refusal")) {
            (Some(ok), None) => Came::Answered(ok.clone()),
            (None, Some(refusal)) => Came::Refused(refusal.clone()),
            _ => panic!("{name}: {ret}"),
        }
    }
}

/// Makes every example of every operation `names` has through both doors of
/// two homes alike, and answers how many were made.
async fn both_doors(chat: bool, names: &[&str]) -> usize {
    let (mut http, mut socket) = (Door::of(chat).await, Door::of(chat).await);
    let (mut made, mut written) = (0, 0);
    for name in names {
        let mut examples = examples(name);
        // Whatever ends a session is asked for last, and once.
        examples.sort_by_key(|(_, accepted)| *accepted);
        for (args, accepted) in examples {
            // What is past a frame's size is no frame: each door refuses
            // that as its own.
            if args.to_string().len() > MOST {
                continue;
            }
            made += 1;
            let key = format!("k{made}");
            let by_http = http.own(name, &args, accepted).await;
            let by_socket = socket.own(name, &args, accepted).await;
            let over_http = http.by_http(name, &by_http, &key).await;
            let over_socket = socket.by_socket(name, &by_socket, &key).await;
            // What is no object is no body of a call's over HTTP, which says
            // so before the Gate reads it as no arguments of the operation.
            if !args.is_object() {
                for came in [&over_http, &over_socket] {
                    let Came::Refused(why) = came else {
                        panic!("{name} {args}: {came:?}")
                    };
                    assert_eq!(why["class"], "invalid_argument", "{name} {args}");
                }
                continue;
            }
            let came = |came: &Came| match came {
                Came::Answered(ok) => Came::Answered(settled(ok, "")),
                Came::Refused(why) => Came::Refused(settled(why, "")),
            };
            assert_eq!(came(&over_http), came(&over_socket), "{name} {args}");
            // What the catalog says is none of an operation's arguments is
            // refused as that, whoever asks.
            if !accepted && let Came::Refused(why) = &over_http {
                assert_eq!(why["class"], "invalid_argument", "{name} {args}");
            }
            if *name == "session.end" && !chat {
                let refused = matches!(over_http, Came::Refused(_));
                assert_eq!(refused, !accepted, "{args}: {over_http:?}");
                if refused {
                    written += 1;
                    continue;
                }
                // Every other example of it was asked for by now.
                assert!(written > 5, "{written}");
                // The socket of a session that ended says so, and closes.
                let told = json!({ "t": "revoke", "reason": "ended" });
                assert_eq!(socket.kernel.next().await, Heard::Said(told));
                assert_eq!(socket.kernel.next().await, Heard::Closed(Some(1000)));
                return made;
            }
        }
    }
    made
}

#[tokio::test]
async fn a_sessions_call_comes_to_the_same_by_either_door() {
    let names: Vec<&str> = OPERATIONS.iter().copied().chain(ANSWERED).collect();
    let made = tokio::time::timeout(WITHIN * 6, both_doors(false, &names));
    assert!(made.await.unwrap() > names.len());
}

#[tokio::test]
async fn a_chats_call_comes_to_the_same_by_either_door() {
    let names: Vec<&str> = OPERATIONS.iter().copied().chain(ANSWERED).collect();
    let made = tokio::time::timeout(WITHIN * 6, both_doors(true, &names));
    assert!(made.await.unwrap() > names.len());
}

#[tokio::test]
async fn a_call_made_again_by_the_other_door_is_the_call_it_was() {
    let (hi, ho) = (json!({ "body": "Hi" }), json!({ "body": "Ho" }));
    for (chat, http_first) in [(false, true), (false, false), (true, true), (true, false)] {
        let mut door = Door::of(chat).await;
        let (first, again, other) = if http_first {
            let first = door.by_http("message.send", &hi, "one").await;
            let again = door.by_socket("message.send", &hi, "one").await;
            (
                first,
                again,
                door.by_socket("message.send", &ho, "one").await,
            )
        } else {
            let first = door.by_socket("message.send", &hi, "one").await;
            let again = door.by_http("message.send", &hi, "one").await;
            (first, again, door.by_http("message.send", &ho, "one").await)
        };
        assert!(matches!(first, Came::Answered(_)), "{first:?}");
        assert_eq!(again, first);
        // It was said once, and its key is no other call's by either door.
        assert_eq!(*door.house.thread.sent.lock().unwrap(), ["Hi"]);
        let Came::Refused(why) = other else {
            panic!("{other:?}")
        };
        assert_eq!(why["reason"], "idempotency_key_reused");
    }
}
