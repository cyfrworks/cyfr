// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Every example of `contracts/generated/conformance/`, made through every
//! surface that offers its operation: in process, over HTTP, over `/sync` and
//! over MCP. What the handler was given, which step refused a call and with
//! what, and what its caller was answered are the same on each.

use std::collections::{BTreeMap, BTreeSet};
use std::net::SocketAddr;

use contracts_gen::model::{Family, Operation};
use contracts_gen::stub_home::session::FRAME_BYTES;
use contracts_gen::stub_home::sync::{Call, FromHome, FromKernel, Place, Sub};
use contracts_gen::stub_home::websocket::Incoming;
use contracts_gen::stub_home::{
    CLASSES, Caller, EXAMPLES, Heard, Made, Outcome, Rejection, STAGES, StubHome, TOOLS, spelled,
};
use serde_json::value::RawValue;
use serde_json::{Value, json};

use crate::support::{As, Http, Kernel, files, read, rejection, root};

/// A way a call is made. Each answers what the home did, or its rejection.
trait Surface {
    fn name(&self) -> &'static str;

    /// Whether it carries what goes beside a call: its key, and its card.
    fn carries_beside(&self) -> bool {
        true
    }

    fn call(&mut self, made: &Made<'_>) -> Outcome;
}

struct InProcess<'h>(&'h StubHome, Caller);

impl Surface for InProcess<'_> {
    fn name(&self) -> &'static str {
        "in process"
    }

    fn call(&mut self, made: &Made<'_>) -> Outcome {
        self.0.call(self.1, made)
    }
}

/// `POST /api/v2/call/<name>`.
struct OverHttp(Http, As);

impl Surface for OverHttp {
    fn name(&self) -> &'static str {
        "HTTP"
    }

    fn call(&mut self, made: &Made<'_>) -> Outcome {
        let mut beside = Vec::new();
        beside.extend(made.idem.map(|key| ("idempotency-key", key)));
        beside.extend(made.confirmation.map(|card| ("cyfr-confirmation", card)));
        let path = format!("/api/v2/call/{}", made.name);
        let answered = self.0.posts(self.1, &path, &beside, made.args);
        assert_eq!(answered.header("cache-control"), Some("no-store"));
        if answered.status == 200 {
            return Ok(answered.body);
        }
        let why = rejection(&serde_json::from_str(&answered.body).unwrap());
        assert_eq!(answered.status, why.status(), "{why:?}");
        Err(why)
    }
}

/// A `call` of `/sync`.
struct OverSync(Kernel, u64);

impl Surface for OverSync {
    fn name(&self) -> &'static str {
        "/sync"
    }

    fn call(&mut self, made: &Made<'_>) -> Outcome {
        self.1 += 1;
        let call = FromKernel::Call(Call::of(
            self.1,
            made.name.to_owned(),
            RawValue::from_string(made.args.to_owned()).unwrap(),
            made.idem.map(str::to_owned),
            made.confirmation.map(str::to_owned),
        ));
        self.0.says(&call);
        let FromHome::Ret(ret) = self.0.frame() else {
            panic!("a call is answered with a ret")
        };
        assert_eq!(ret.id, self.1);
        match ret.refusal {
            Some(why) => Err(why),
            None => Ok(ret.ok.unwrap().get().to_owned()),
        }
    }
}

/// `tools/call` of `POST /mcp`.
struct OverMcp(Http, As);

impl Surface for OverMcp {
    fn name(&self) -> &'static str {
        "MCP"
    }

    fn carries_beside(&self) -> bool {
        false
    }

    fn call(&mut self, made: &Made<'_>) -> Outcome {
        let params = format!(
            r#"{{"name":{},"arguments":{}}}"#,
            json!(made.name),
            made.args
        );
        let body = format!(r#"{{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{params}}}"#);
        let answered = self.0.posts(self.1, "/mcp", &[], &body);
        assert_eq!(answered.status, 200);
        let reply: BTreeMap<String, Box<RawValue>> = serde_json::from_str(&answered.body).unwrap();
        assert_eq!(reply["id"].get(), "7");
        if let Some(error) = reply.get("error") {
            let error: Value = serde_json::from_str(error.get()).unwrap();
            let why = rejection(&error["data"]);
            assert_eq!(error["code"], why.mcp_code(), "{why:?}");
            assert_eq!(error["message"], why.message);
            return Err(why);
        }
        let result: Value = serde_json::from_str(reply["result"].get()).unwrap();
        assert_eq!(result["isError"], false);
        let text = result["content"][0]["text"].as_str().unwrap();
        // The same answer twice: as text, and as what it is.
        let structured: Value = serde_json::from_str(text).unwrap();
        assert_eq!(result["structuredContent"], structured);
        Ok(text.to_owned())
    }
}

/// The surfaces of the home at `host` for a person, or for their key.
fn surfaces(home: &StubHome, host: SocketAddr, who: As) -> Vec<Box<dyn Surface + '_>> {
    let caller = match who {
        As::Person => Caller::Person,
        As::Key => Caller::Key,
        As::Nobody => Caller::Nobody,
    };
    let mut surfaces: Vec<Box<dyn Surface>> = vec![
        Box::new(InProcess(home, caller)),
        Box::new(OverHttp(Http::connects(host), who)),
    ];
    if who == As::Person {
        let mut kernel = Kernel::connects(host, who);
        assert!(matches!(kernel.frame(), FromHome::Ready(_)));
        surfaces.push(Box::new(OverSync(kernel, 0)));
    } else {
        // An agent has a key, and no session.
        surfaces.push(Box::new(OverMcp(Http::connects(host), who)));
    }
    surfaces
}

fn made<'c>(name: &'c str, args: &'c str) -> Made<'c> {
    Made {
        name,
        args,
        idem: None,
        confirmation: None,
    }
}

/// The least a call says beside its arguments in a frame of `/sync`.
fn fits(args: &str) -> bool {
    args.len() + 256 <= FRAME_BYTES
}

/// One call through `surface`: what the handler was given of it, and how it
/// was answered. A change that waits for its person is made again naming the
/// card, and that it waited is told beside it.
fn through(
    home: &StubHome,
    surface: &mut dyn Surface,
    name: &str,
    args: &str,
) -> (Vec<Heard>, Option<Rejection>, Outcome) {
    let mut outcome = surface.call(&made(name, args));
    let mut waited = None;
    if let Err(why) = &outcome
        && let Some(card) = why.card.clone()
    {
        assert_eq!(
            home.heard(),
            [],
            "{name}: nothing is done before it is signed for"
        );
        waited = outcome.err();
        outcome = surface.call(&Made {
            confirmation: Some(&card),
            ..made(name, args)
        });
    }
    (home.heard(), waited, outcome)
}

/// Every operation, with its family's file of examples.
fn operations(home: &StubHome) -> impl Iterator<Item = (&Family, &Operation, Value)> {
    home.families().iter().flat_map(|family| {
        let mut file = read(&format!("{EXAMPLES}/{}.json", family.name));
        family.operations.iter().map(move |op| {
            let examples = file["operations"][&op.name].take();
            (family, op, examples)
        })
    })
}

#[test]
fn every_example_is_the_same_call_on_every_surface() {
    let home = StubHome::read(&root()).unwrap();
    let mut made = BTreeMap::<&'static str, usize>::new();
    // Those that no frame carries, which a kernel does not send.
    let mut too_long = BTreeSet::new();
    let served = home.while_served(|host| {
        for (_, op, examples) in operations(&home) {
            let who = match op.caller.as_str() {
                "key" => vec![As::Key],
                "person" => vec![As::Person],
                _ => vec![As::Person, As::Key],
            };
            let mut surfaces: Vec<_> = who
                .into_iter()
                .flat_map(|who| surfaces(&home, host, who))
                .collect();
            for case in examples["calls"].as_array().unwrap() {
                let args = spelled(&case["args"]).to_string();
                let why = format!("{}: {}", op.name, case["why"]);
                let mut first: Option<(Vec<Heard>, Option<Rejection>, Outcome)> = None;
                for surface in &mut surfaces {
                    let on = surface.name();
                    if on == "MCP" && !op.mcp {
                        continue;
                    }
                    if on == "/sync" && !fits(&args) {
                        assert_eq!(case["expect"], "refused", "{why}: no kernel can send it");
                        too_long.insert(why.clone());
                        continue;
                    }
                    let came = through(&home, surface.as_mut(), &op.name, &args);
                    *made.entry(on).or_default() += 1;
                    let (heard, waited, outcome) = &came;
                    match (case["expect"].as_str().unwrap(), outcome) {
                        ("accepted", Ok(_)) => {
                            let given = Heard {
                                name: op.name.clone(),
                                args: args.clone(),
                            };
                            assert_eq!(*heard, [given], "{why}, {on}");
                            // It waited for a signature exactly when it is
                            // to be signed for.
                            assert_eq!(waited.is_some(), op.fresh.is_some(), "{why}, {on}");
                        }
                        ("refused", Err(rejection)) => {
                            let met = (&*rejection.class, &*rejection.stage);
                            assert_eq!(met, ("invalid_argument", "shaped"), "{why}, {on}");
                            assert_eq!(*heard, [], "{why}, {on}: it reached the handler");
                        }
                        (expected, came) => panic!("{why}, {on}: {expected}, and came {came:?}"),
                    }
                    match &first {
                        None => first = Some(came),
                        Some(first) => assert_eq!(came, *first, "{why}, {on}"),
                    }
                }
            }
        }
    });
    served.unwrap();
    let calls = |on: &str| made.get(on).copied().unwrap_or_default();
    for on in ["in process", "HTTP", "/sync", "MCP"] {
        assert!(calls(on) >= 30, "{made:?}");
    }
    assert!(
        calls("/sync") + too_long.len() <= calls("in process"),
        "{made:?}"
    );
    // A document at its most is as long as a frame may be.
    assert_eq!(
        too_long,
        BTreeSet::from([r#"run.start: "input a member given its most""#.to_owned()])
    );
}

#[test]
fn every_answer_is_the_same_on_every_surface_and_as_it_is_declared() {
    let home = StubHome::read(&root()).unwrap();
    let served = home.while_served(|host| {
        for (_, op, examples) in operations(&home) {
            let args = spelled(&examples["calls"][0]["args"]).to_string();
            let who = if op.caller == "person" {
                As::Person
            } else {
                As::Key
            };
            let mut surfaces = surfaces(&home, host, who);
            if op.caller == "any" {
                surfaces.extend(self::surfaces(&home, host, As::Person));
            }
            let declared = examples["answers"].as_object().unwrap();
            let named: Vec<&str> = op.answers.iter().map(|(name, _)| &**name).collect();
            assert_eq!(declared.keys().collect::<Vec<_>>(), named, "{}", op.name);
            for (answer, sizes) in declared {
                for size in ["least", "most"] {
                    let whole = spelled(&sizes[size]).to_string();
                    home.answers(&op.name, Ok(whole.clone()));
                    for surface in &mut surfaces {
                        if surface.name() == "MCP" && !op.mcp {
                            continue;
                        }
                        let (.., came) = through(&home, surface.as_mut(), &op.name, &args);
                        let on = surface.name();
                        assert_eq!(came.as_ref(), Ok(&whole), "{} {answer}, {on}", op.name);
                    }
                }
            }
            // What its owner refuses is told alike too, whatever the class.
            for (class, ..) in CLASSES {
                if class == "confirmation_required" {
                    continue;
                }
                let why = Rejection::new(class, "handler", "of_the_owner", "It is not done.");
                home.answers(&op.name, Err(why.clone()));
                for surface in &mut surfaces {
                    if surface.name() == "MCP" && !op.mcp {
                        continue;
                    }
                    let (.., came) = through(&home, surface.as_mut(), &op.name, &args);
                    assert_eq!(came, Err(why.clone()), "{}, {}", op.name, surface.name());
                }
            }
        }
    });
    served.unwrap();
}

/// What is refused for another reason than its arguments, by the same step
/// wherever it is asked.
#[test]
fn who_may_not_is_told_so_by_the_same_step() {
    let home = StubHome::read(&root()).unwrap();
    let refused = |came: Outcome| {
        let why = came.unwrap_err();
        (why.class, why.stage, why.reason)
    };
    let as_said = |class: &str, stage: &str, reason: &str| {
        (class.to_owned(), stage.to_owned(), reason.to_owned())
    };
    let not_offered = as_said("not_found", "known", "not_offered_here");
    let served = home.while_served(|host| {
        let mut nobodys = surfaces(&home, host, As::Nobody);
        let mut keys = surfaces(&home, host, As::Key);
        let mut persons = surfaces(&home, host, As::Person);
        for (_, op, examples) in operations(&home) {
            let args = spelled(&examples["calls"][0]["args"]).to_string();
            let of = made(&op.name, &args);
            for surface in &mut nobodys {
                let on = format!("{}, {}", op.name, surface.name());
                let expected = if surface.name() == "MCP" && !op.mcp {
                    not_offered.clone()
                } else {
                    as_said("unauthenticated", "who", "not_signed_in")
                };
                assert_eq!(refused(surface.call(&of)), expected, "{on}");
            }
            for (surfaces, class) in [(&mut keys, "person"), (&mut persons, "key")] {
                for surface in surfaces.iter_mut() {
                    let on = format!("{}, {}", op.name, surface.name());
                    if surface.name() == "MCP" && !op.mcp {
                        assert_eq!(refused(surface.call(&of)), not_offered, "{on}");
                    } else if op.caller == class {
                        let expected = as_said("forbidden", "who", "caller_not_allowed");
                        assert_eq!(refused(surface.call(&of)), expected, "{on}");
                    }
                }
            }
        }
        for surface in keys.iter_mut().chain(&mut persons) {
            for name in ["message.gone", "system.cards"] {
                let came = refused(surface.call(&made(name, "{}")));
                assert_eq!(came, not_offered, "{name}, {}", surface.name());
            }
        }
        assert_eq!(home.heard(), []);
        // Over the socket, whoever has no session has none of it.
        for who in [As::Nobody, As::Key] {
            let mut kernel = Kernel::connects(host, who);
            let FromHome::Revoke(revoke) = kernel.frame() else {
                panic!("there is no session")
            };
            assert_eq!(revoke.reason, "no_session");
            assert_eq!(kernel.hears(), Incoming::Close(Some(1000)));
        }
    });
    served.unwrap();
}

/// A card is one call's, and it lets no other one on.
#[test]
fn a_signature_is_for_the_call_it_was_asked_for() {
    let home = StubHome::read(&root()).unwrap();
    let served = home.while_served(|host| {
        let mut signed_for = 0;
        for (_, op, examples) in operations(&home).filter(|(_, op, _)| op.fresh.is_some()) {
            let [args, other] = [0, 1].map(|at| spelled(&examples["calls"][at]["args"]));
            let args = args.to_string();
            // The same call but for one space is another.
            let other = match other.to_string() {
                other if other == args => args.replacen('{', "{ ", 1),
                other => other,
            };
            for surface in &mut surfaces(&home, host, As::Person) {
                let mut cards = [&args, &other].map(|args| {
                    let why = surface.call(&made(&op.name, args)).unwrap_err();
                    assert_eq!(
                        (&*why.class, &*why.stage),
                        ("confirmation_required", "fresh")
                    );
                    why.card.unwrap()
                });
                assert_ne!(cards[0], cards[1], "{}", op.name);
                cards.reverse();
                for (args, card) in [&args, &other].into_iter().zip(&cards) {
                    let why = surface.call(&Made {
                        confirmation: Some(card),
                        ..made(&op.name, args)
                    });
                    let own = why.unwrap_err().card;
                    assert!(own.is_some_and(|own| own != *card), "{}", op.name);
                }
                assert_eq!(home.heard(), [], "{}, {}", op.name, surface.name());
                signed_for += 1;
            }
            // A key has no person beside it who could sign.
            let why = home.call(Caller::Key, &made(&op.name, &args)).unwrap_err();
            assert_eq!(why.class, "forbidden");
        }
        assert!(signed_for >= 6, "{signed_for}");
    });
    served.unwrap();
}

/// A key is one call's, whichever surface it is asked again on.
#[test]
fn a_call_is_done_once_under_its_key_on_whichever_surface() {
    let home = StubHome::read(&root()).unwrap();
    let served = home.while_served(|host| {
        let mut surfaces = surfaces(&home, host, As::Person);
        let mut asked = 0;
        for (at, (_, op, examples)) in operations(&home).enumerate() {
            let args = spelled(&examples["calls"][0]["args"]).to_string();
            let other = spelled(&examples["calls"][1]["args"]).to_string();
            let key = format!("k{at}");
            let mut answers = Vec::new();
            for surface in surfaces.iter_mut().filter(|it| it.carries_beside()) {
                let mut keyed = Made {
                    idem: Some(&key),
                    ..made(&op.name, &args)
                };
                let mut came = surface.call(&keyed);
                let card = came.as_ref().err().and_then(|why| why.card.clone());
                if let Some(card) = &card {
                    keyed.confirmation = Some(card);
                    came = surface.call(&keyed);
                }
                answers.push(came);
            }
            let heard = home.heard().len();
            let reused = surfaces[1].call(&Made {
                idem: Some(&key),
                ..made(&op.name, &other)
            });
            let reused = reused.map_err(|why| why.reason);
            match op.replay.as_str() {
                "keyed" => {
                    assert_eq!(heard, 1, "{}", op.name);
                    assert!(answers.iter().all(|it| *it == answers[0]), "{}", op.name);
                    if args != other && op.fresh.is_none() {
                        assert_eq!(reused, Err("idempotency_key_reused".to_owned()));
                        asked += 1;
                    }
                }
                "never" => {
                    assert_eq!(heard, 1, "{}", op.name);
                    for again in &answers[1..] {
                        let why = again.as_ref().unwrap_err();
                        assert_eq!((&*why.stage, &*why.reason), ("once", "already_answered"));
                    }
                }
                _ => assert_eq!(heard, answers.len(), "{}", op.name),
            }
            home.heard();
        }
        assert!(asked > 0, "no key was asked for another call");
    });
    served.unwrap();
}

/// Each stream's subjects are read or refused as they say, and its items come
/// at their least and their most.
#[test]
fn every_stream_opens_in_process_and_over_the_socket_alike() {
    let home = StubHome::read(&root()).unwrap();
    let served = home.while_served(|host| {
        let mut kernel = Kernel::connects(host, As::Person);
        assert!(matches!(kernel.frame(), FromHome::Ready(_)));
        let (mut id, mut opened) = (0, 0);
        for family in home.families() {
            let file = read(&format!("{EXAMPLES}/{}.json", family.name));
            for stream in &family.streams {
                let examples = &file["streams"][&stream.name];
                for case in examples["subjects"].as_array().unwrap() {
                    let why = format!("{}: {}", stream.name, case["why"]);
                    let subject = spelled(&case["args"]).to_string();
                    let own = home.open(Caller::Person, &stream.name, &subject);
                    id += 1;
                    kernel.says(&FromKernel::Sub(Sub::of(
                        id,
                        stream.name.clone(),
                        RawValue::from_string(subject).unwrap(),
                        Some(Place(0)),
                        Some(8),
                    )));
                    if case["expect"] == "refused" {
                        let refused = own.unwrap_err();
                        let met = (&*refused.class, &*refused.stage);
                        assert_eq!(met, ("invalid_argument", "shaped"), "{why}");
                        let FromHome::End(end) = kernel.frame() else {
                            panic!("{why}: it opened")
                        };
                        assert_eq!((end.id, &*end.reason), (id, "refused"), "{why}");
                        continue;
                    }
                    assert_eq!(own, Ok(&*stream.lane), "{why}");
                    for (seq, size) in [(1, "least"), (2, "most")] {
                        let FromHome::Ev(ev) = kernel.frame() else {
                            panic!("{why}: no item")
                        };
                        assert_eq!((ev.id, ev.seq), (id, seq), "{why}");
                        let declared = spelled(&examples["items"][size]).to_string();
                        assert_eq!(ev.data.get(), declared, "{why}");
                    }
                    opened += 1;
                }
            }
        }
        assert!(opened >= 4);
    });
    served.unwrap();
}

/// What an agent is told of a tool is what the tool is: its schemas take
/// what is accepted and what is answered. What they pass and the home
/// refuses is what no schema says.
#[test]
fn an_agents_schemas_say_what_its_tools_do() {
    let home = StubHome::read(&root()).unwrap();
    let served = home.while_served(|host| {
        let mut http = Http::connects(host);
        let list = r#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#;
        let listed = http.posts(As::Key, "/mcp", &[], list);
        let listed: Value = serde_json::from_str(&listed.body).unwrap();
        listed["result"]["tools"].as_array().unwrap().clone()
    });
    let mut tools = served.unwrap();
    let from_files = files(TOOLS)
        .iter()
        .flat_map(|name| {
            read(&format!("{TOOLS}/{name}"))["tools"]
                .as_array()
                .unwrap()
                .clone()
        })
        .collect::<Vec<_>>();
    assert_eq!(tools, from_files);
    let mut passed = Vec::new();
    for (_, op, examples) in operations(&home).filter(|(_, op, _)| op.mcp) {
        let tool = tools.remove(0);
        assert_eq!(tool["name"], op.name);
        let takes = |schema: &str, value: &Value| {
            let schema = jsonschema::draft202012::new(&tool[schema]).unwrap();
            schema.is_valid(value)
        };
        for case in examples["calls"].as_array().unwrap() {
            let args = spelled(&case["args"]);
            if case["expect"] == "accepted" {
                assert!(takes("inputSchema", &args), "{}: {}", op.name, case["why"]);
            } else if takes("inputSchema", &args) {
                passed.push(case["why"].as_str().unwrap().to_owned());
            }
        }
        for sizes in examples["answers"].as_object().unwrap().values() {
            for size in ["least", "most"] {
                assert!(takes("outputSchema", &spelled(&sizes[size])), "{}", op.name);
            }
        }
    }
    assert!(tools.is_empty(), "a tool of no operation: {tools:?}");
    assert_eq!(passed, ["input a member given its most"]);
}

/// What comes to a door and is no call of it.
#[test]
fn a_door_answers_what_is_no_call_too() {
    let home = StubHome::read(&root()).unwrap();
    let served = home.while_served(|host| {
        let mut http = Http::connects(host);
        let json = ("content-type", "application/json");
        let call = "POST /api/v2/call/thread.stop";
        let evil = ("origin", "http://evil.example");
        for (why, who, line, headers, body, status, reason) in [
            ("nothing there", As::Key, "GET /nothing", vec![], "", 404, "not_found"),
            ("another verb", As::Key, "GET /mcp", vec![], "", 405, "not_found"),
            ("no socket asked for", As::Person, "GET /sync", vec![], "", 426, "not_found"),
            ("another type", As::Key, call, vec![("content-type", "text/plain")], "{}", 400, "body_unreadable"),
            ("no JSON", As::Key, call, vec![json], "{", 400, "body_unreadable"),
            ("another page", As::Key, call, vec![json, evil], "{}", 403, "another_origin"),
            ("a cookie from no page", As::Nobody, call, vec![json, ("cookie", "cyfr_session=one")], "{}", 403, "another_origin"),
        ] {
            let answered = http.asks(who, line, &headers, body);
            assert_eq!(answered.status, status, "{why}");
            let said = rejection(&serde_json::from_str(&answered.body).unwrap());
            assert_eq!((&*said.stage, &*said.reason), ("surface", reason), "{why}");
        }
        let mut said = |body: &str| -> Value {
            let answered = http.posts(As::Key, "/mcp", &[], body);
            assert_eq!(answered.status, 200, "{body}");
            serde_json::from_str(&answered.body).unwrap()
        };
        assert_eq!(said("{")["error"]["code"], -32700);
        assert_eq!(said("[]")["error"]["code"], -32600);
        assert_eq!(said(r#"{"jsonrpc":"1.0","method":"ping"}"#)["error"]["code"], -32600);
        let unknown = said(r#"{"jsonrpc":"2.0","id":"a","method":"resources/read"}"#);
        assert_eq!((&unknown["id"], &unknown["error"]["code"]), (&json!("a"), &json!(-32601)));
        let nameless = said(r#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{}}"#);
        assert_eq!(nameless["error"]["code"], -32602);
        assert_eq!(said(r#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#)["result"], json!({}));
        // A cookie lends an agent nothing.
        let body = r#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"message.send","arguments":{"body":"Hi"}}}"#;
        let answered = http.posts(As::Person, "/mcp", &[], body);
        let answered: Value = serde_json::from_str(&answered.body).unwrap();
        assert_eq!(answered["error"]["data"]["class"], "unauthenticated");
    });
    served.unwrap();
}

/// A rejection is one of `rejection.json`, and its status and code are what
/// the carried wire says they are.
#[test]
fn a_rejection_is_the_one_every_surface_writes() {
    let vectors = read("contracts/vectors/rejection.json");
    let classes: Vec<&str> = CLASSES.iter().map(|(class, ..)| *class).collect();
    assert_eq!(vectors["classes"], json!(classes));
    assert_eq!(vectors["stages"], json!(STAGES));
    let raw = |value: &Value| RawValue::from_string(value.to_string()).unwrap();
    for case in vectors["rejections"].as_array().unwrap() {
        let read = Rejection::read(&raw(&case["rejection"])).expect("a rejection");
        assert_eq!(json!(read), case["rejection"]);
        assert_eq!(json!(read.card), case["card"]);
    }
    let confirm = &vectors["confirm"];
    let card = confirm["card"].as_str().unwrap().to_owned();
    assert_eq!(json!(Rejection::confirm(card)), confirm["rejection"]);
    for case in vectors["refused"].as_array().unwrap() {
        assert!(
            Rejection::read(&raw(&case["rejection"])).is_none(),
            "{}",
            case["why"]
        );
    }
    let codes = read("tests/fixtures/mcp_wire.json")["error_codes"].take();
    for (class, code) in [
        ("invalid_argument", &codes["jsonrpc"]["invalid_params"]),
        ("not_found", &codes["jsonrpc"]["resource_not_found"]),
        ("unauthenticated", &codes["cyfr"]["auth_invalid"]),
        ("forbidden", &codes["cyfr"]["insufficient_permissions"]),
        ("cancelled", &codes["cyfr"]["request_cancelled"]),
        ("stale", &codes["cyfr"]["conflict"]),
    ] {
        assert_eq!(
            json!(Rejection::new(class, "handler", "a", "b").mcp_code()),
            *code
        );
    }
    for (class, code) in codes["cyfr"].as_object().unwrap() {
        if classes.contains(&&**class) {
            let ours = Rejection::new(class, "handler", "a", "b").mcp_code();
            assert_eq!(json!(ours), *code, "{class}");
        }
    }
}
