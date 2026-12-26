// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The driver's frames and messages against `browser_frames.json`, which
//! the driver is held to, and what is under way against a driver that is
//! scripted.

use std::ops::RangeInclusive;

use prima::json::Members;
use prima::testkit::{Vectors, case_bytes, cases, integer, text, vectors};
use proptest::prelude::*;
use serde_json::{Value, json};

use super::flight::{Ask, Failed, Flight, Heard, NotAsked, NotSent};
use super::frame::{Decoder, encode};
use super::message::{Act, Bytes, FromDriver, Op, Size, Tab, Tabs, ToDriver, Whose};
use super::person::Person;
use super::put::{NotPut, Put, PutFile};
use super::*;

fn wire() -> Vectors {
    vectors("browser_frames")
}

/// `plain_entry` is what a tincture's page is served as, which its server
/// answers for and not Opus.
#[test]
fn every_section_is_read() {
    let read = [
        "start",
        "max_to_host",
        "max_to_driver",
        "max_response",
        "end_ms",
        "page_host",
        "screen",
        "put",
        "call",
        "page_event",
        "encode",
        "decode",
        "messages",
        "person",
    ];
    wire().assert_sections(&read, &["plain_entry"]);
}

#[test]
fn the_bounds_are_the_vectors() {
    let wire = wire();
    let bound = |name: &str| integer(wire.section(name));
    assert_eq!(bound("max_to_host"), MAX_TO_HOST as u64);
    assert_eq!(bound("max_to_driver"), MAX_TO_DRIVER as u64);
    assert_eq!(bound("max_response"), MAX_RESPONSE as u64);
    assert_eq!(bound("end_ms"), END_MS);
    assert_eq!(text(wire.section("page_host")), PAGE_HOST);
    let screen = json!({"part_bytes": SCREEN_PART_BYTES, "in_flight": SCREEN_IN_FLIGHT});
    assert_eq!(*wire.section("screen"), screen);
    let put = json!({
        "max_bytes": PUT_MAX_BYTES, "max_files": PUT_MAX_FILES, "part_bytes": PUT_PART_BYTES,
    });
    assert_eq!(*wire.section("put"), put);
    assert_eq!(*wire.section("call"), json!({"max_body": CALL_MAX_BODY}));
    // Every frame begins as the vectors say.
    let begins = text(wire.section("start"));
    assert!(encode("{}").starts_with(begins.as_bytes()));
}

#[test]
fn every_body_is_the_frame_the_vectors_say() {
    for case in wire().cases("encode") {
        let frame = encode(text(&case["body"]));
        assert_eq!(frame, text(&case["frame"]).as_bytes(), "{}", case["name"]);
    }
}

#[test]
fn a_stream_is_cut_into_the_bodies_the_vectors_say() {
    for case in wire().cases("decode") {
        let mut decoder = Decoder::new(usize::try_from(integer(&case["max"])).unwrap());
        let pieces = cases(&case["stream"]).iter();
        let bodies = pieces.flat_map(|piece| decoder.feed(text(piece).as_bytes()));
        let bodies: Vec<_> = bodies.map(|it| String::from_utf8(it).unwrap()).collect();
        let expected: Vec<_> = case["frames"]
            .as_array()
            .unwrap()
            .iter()
            .map(text)
            .collect();
        assert_eq!(bodies, expected, "{}", case["name"]);
        assert_eq!(
            decoder.held(),
            text(&case["rest"]).as_bytes(),
            "{}",
            case["name"]
        );
    }
}

fn body(frame: &[u8]) -> Vec<u8> {
    let mut bodies = Decoder::new(MAX_TO_DRIVER).feed(frame);
    assert_eq!(bodies.len(), 1);
    bodies.remove(0)
}

fn value(body: &[u8]) -> Value {
    serde_json::from_slice(body).unwrap()
}

/// What `line` says, read as `from`'s and written again.
fn read(from: &str, line: &Value) -> Option<Value> {
    let line = line.to_string();
    match from {
        "driver" => {
            let read = FromDriver::read(line.as_bytes())?;
            Some(value(read.body().as_bytes()))
        }
        "host" => {
            let read = ToDriver::read(line.as_bytes())?;
            Some(value(&body(&read.frame().unwrap())))
        }
        _ => panic!("nobody is {from}"),
    }
}

/// Every message is the vectors', from whichever side says it, with exactly
/// the members they give it.
#[test]
fn every_message_is_the_vectors_member_by_member() {
    let wire = wire();
    let messages = wire.section("messages").as_object().unwrap();
    for (name, message) in messages {
        let sides: Vec<&str> = text(&message["from"]).split(" and ").collect();
        let names = |of: &str| -> Vec<&str> {
            let listed = message.get(of).and_then(Value::as_array);
            listed.into_iter().flatten().map(text).collect()
        };
        let (always, may) = (names("fields"), names("optional"));
        let example = &message["example"];
        for from in ["host", "driver"] {
            if !sides.contains(&from) {
                assert_eq!(read(from, example), None, "{name} from the {from}");
                continue;
            }
            assert_eq!(read(from, example).as_ref(), Some(example), "{name}");
            for member in always.iter().filter(|member| **member != "t") {
                let mut without = example.clone();
                without.as_object_mut().unwrap().remove(*member);
                // A call is still to be answered where its number reads.
                if (&**name, *member) == ("call", "id") || name != "call" {
                    assert_eq!(read(from, &without), None, "{name} without {member}");
                }
                let mut null = example.clone();
                null[*member] = Value::Null;
                if (&**name, *member) == ("call", "id") || name != "call" {
                    assert_eq!(read(from, &null), None, "{name} with no {member}");
                }
            }
            for member in ["error", "of", "thread"] {
                if always.contains(&member) {
                    continue;
                }
                let mut more = example.clone();
                more[member] = if member == "of" { json!(3) } else { json!("a") };
                let expected = may.contains(&member).then(|| more.clone());
                if name != "call" {
                    assert_eq!(read(from, &more), expected, "{name} with {member}");
                }
            }
        }
    }
    for unread in [json!({"t": "shell", "id": 1}), json!([]), json!({"id": 1})] {
        assert_eq!(read("driver", &unread), None);
    }
}

/// A call of which only its number reads is still somebody's who waits.
#[test]
fn a_call_that_does_not_read_is_known_by_its_number() {
    let example = wire().section("messages")["call"]["example"].clone();
    let called = |change: fn(&mut Value)| {
        let mut call = example.clone();
        change(&mut call);
        FromDriver::read(call.to_string().as_bytes())
    };
    let unread = Some(FromDriver::Called(3, None));
    assert!(called(|_| {}) != unread);
    assert!(called(|call| call["body"] = json!("no base64")) == unread);
    assert!(called(|call| call["put"] = json!("14")) == unread);
    assert!(called(|call| call["op"] = json!("invoke")) == unread);
    let bytes = |count| json!(prima::b64::encode(&vec![7; count]));
    let mut long = example.clone();
    long["body"] = bytes(CALL_MAX_BODY);
    assert!(FromDriver::read(long.to_string().as_bytes()) != unread);
    assert!(long.to_string().len() <= MAX_TO_HOST);
    long["body"] = bytes(CALL_MAX_BODY + 1);
    assert!(FromDriver::read(long.to_string().as_bytes()) == unread);
}

/// The driver hands a page the token and the event the home wrote, and
/// nothing beside them.
#[test]
fn an_event_is_written_with_what_its_page_hears() {
    let heard = wire().section("page_event").clone();
    assert!(heard.as_object().unwrap().keys().eq(["detail", "type"]));
    let detail = &heard["detail"];
    let event = prima::json::read(detail["event"].to_string().as_bytes()).unwrap();
    let mut flight = shown();
    flight.says(json!({"t": "call", "id": 3, "win": "thr", "put": 1, "body": ""}));
    let event = event.as_object().unwrap().clone();
    let frame = flight.flight.tell(3, text(&detail["ev"]), event).unwrap();
    let mut expected = detail.clone();
    expected["t"] = json!("event");
    expected["id"] = json!(3);
    assert_eq!(value(&body(&frame)), expected);
}

fn members(value: &Value) -> Members {
    let read = prima::json::read(value.to_string().as_bytes()).unwrap();
    read.as_object().unwrap().clone()
}

/// `switches`, `tz`, `accept_language` and `languages` are what the driver
/// then does with them, and `refuse_values` is its own reading of the
/// argument, which the home writes from what it read.
#[test]
fn a_person_is_what_the_driver_is_started_with_or_nothing_is() {
    let person = wire().section("person").clone();
    let known = person.as_object().unwrap().keys();
    assert!(known.eq(["accept", "comment", "refuse", "refuse_values"]));
    // The zones the vectors take are in the database, and of those they
    // refuse the one that is spelled as a zone is not.
    let database = |zone: &str| zone != "Mars/Olympus_Mons";
    for case in cases(&person["accept"]) {
        let read = Person::read(&members(&case["person"]), database).unwrap();
        let argv: Vec<_> = case["argv"].as_array().unwrap().iter().map(text).collect();
        assert_eq!(read.args(), argv, "{}", case["name"]);
    }
    for case in cases(&person["refuse"]) {
        let read = Person::read(&members(&case["person"]), database);
        assert_eq!(read, None, "{}", case["name"]);
    }
    for case in cases(&person["refuse_values"]) {
        let is_ours =
            |value: prima::json::Value| Person::read(value.as_object()?, database).map(|_| ());
        let read = prima::json::read(text(&case["value"]).as_bytes()).ok();
        assert_eq!(read.and_then(is_ours), None, "{}", case["name"]);
    }
}

/// A flight, and what its driver was written.
struct Driven {
    flight: Flight,
    written: Vec<Value>,
}

impl Driven {
    fn starting() -> Self {
        Self {
            flight: Flight::begun(),
            written: Vec::new(),
        }
    }

    /// One whose browser runs.
    fn ready() -> Self {
        let mut driven = Self::starting();
        let heard = driven.says(json!({"t": "hello", "v": 1, "chunk": 4, "keep_ms": 1_000}));
        assert!(heard == [Heard::Ready]);
        driven
    }

    fn took(&mut self, taken: super::flight::Taken) -> Vec<Heard> {
        let written = taken.write.iter().map(|frame| value(&body(frame)));
        self.written.extend(written);
        taken.heard
    }

    /// The driver says `message`: what is heard of it.
    fn says(&mut self, message: Value) -> Vec<Heard> {
        let taken = self.flight.take(&encode(&message.to_string()));
        self.took(taken)
    }

    /// Its output is replaced by its tail.
    fn tail(&mut self, messages: &[Value]) -> Vec<Heard> {
        let frames = messages.iter().map(|message| encode(&message.to_string()));
        let taken = self.flight.take_tail(&frames.collect::<Vec<_>>().concat());
        self.took(taken)
    }

    /// Asks, and answers the request's id and what was written for it.
    fn asks(&mut self, ask: Ask) -> (u64, Vec<Value>) {
        let sent = self.flight.ask("thr".to_owned(), ask).ok().unwrap();
        let frames = sent.frames.map(|frame| value(&body(&frame)));
        (sent.id, frames.collect())
    }

    /// What was written since this was last asked.
    fn wrote(&mut self) -> Vec<Value> {
        std::mem::take(&mut self.written)
    }
}

fn act() -> Ask {
    Ask::Act(Act::Read, Members::new())
}

fn chunk(id: u64, seq: u64, of: u64, part: &str) -> Value {
    let part = prima::b64::encode(part.as_bytes());
    json!({"t": "res", "id": id, "seq": seq, "of": of, "part": part})
}

fn ack(id: u64, seq: u64) -> Value {
    json!({"t": "ack", "id": id, "seq": seq})
}

fn answered(id: u64, answer: &Value) -> Heard {
    Heard::Answered {
        id,
        answer: Ok(members(answer)),
    }
}

fn failed(id: u64, failed: Failed) -> Heard {
    Heard::Answered {
        id,
        answer: Err(failed),
    }
}

fn put(files: &[(&str, usize)]) -> Put {
    let files = files.iter().enumerate().map(|(at, (path, bytes))| PutFile {
        path: (*path).to_owned(),
        content_type: "text/html".to_owned(),
        bytes: vec![u8::try_from(at).unwrap() + 1; *bytes],
    });
    let root = "/t/ath/local/page".to_owned();
    Put::of(root, files.clone().next().unwrap().path, files.collect())
        .ok()
        .unwrap()
}

/// One whose window shows the put of request 1.
fn shown() -> Driven {
    let mut driven = Driven::ready();
    let (id, _) = driven.asks(Ask::Page(put(&[("index.html", 3)])));
    assert_eq!(id, 1);
    driven.says(json!({"t": "windows", "names": ["thr"]}));
    let heard = driven.says(chunk(id, 0, 1, r#"{"ok":{}}"#));
    assert!(heard == [answered(id, &json!({}))]);
    driven.wrote();
    driven
}

#[test]
fn nothing_is_asked_of_a_browser_that_does_not_run() {
    let mut early = Flight::begun();
    assert_eq!(
        early.ask("thr".to_owned(), act()).err(),
        Some(NotAsked::NotReady)
    );
    let hello = |v: u64| json!({"t": "hello", "v": v, "chunk": 4, "keep_ms": 1_000});
    let mut refused = hello(1);
    refused["error"] = json!("The browser could not start: no screen.");
    let said = Heard::NotStarted("The browser could not start: no screen.".to_owned());
    for (hello, heard) in [(refused, said), (hello(2), Heard::OtherVersion)] {
        let mut driven = Driven::starting();
        // What comes before its hello is not its to say.
        assert!(driven.says(json!({"t": "windows", "names": []})).is_empty());
        assert!(driven.says(hello) == [heard]);
        let asked = driven.flight.ask("thr".to_owned(), act());
        assert_eq!(asked.err(), Some(NotAsked::NotReady));
    }
    let mut driven = Driven::ready();
    assert!(driven.says(hello(1)).is_empty());
    assert!(driven.says(json!({"t": "bye"})) == [Heard::Bye]);
    let asked = driven.flight.ask("thr".to_owned(), act());
    assert_eq!(asked.err(), Some(NotAsked::NotReady));
}

/// Aqua's tool names each of its own actions, and none of what the home
/// alone asks for.
#[test]
fn an_action_is_one_of_aqua_s_own() {
    for act in Act::ALL {
        assert_eq!(act.op().word(), act.word());
    }
    let home = Op::ALL.iter().filter(|op| Act::of(op.word()).is_none());
    let home: Vec<_> = home.map(|op| op.word()).collect();
    assert_eq!(home, ["page", "screen", "putaway", "restore"]);
}

#[test]
fn an_answer_is_put_together_from_its_chunks_in_order() {
    let mut driven = Driven::ready();
    let open = json!({"url": "https://example.com/"});
    let (first, written) = driven.asks(Ask::Act(Act::Open, members(&open)));
    let request = json!({"t": "req", "id": first, "win": "thr", "op": "open", "args": open});
    assert_eq!(written, [request]);
    let (second, _) = driven.asks(act());
    assert!(second > first);
    let text = [r#"{"ok":"#, r#"{"title""#, r#":"é"}}"#];
    for (seq, part) in (0..2).zip(text) {
        assert!(driven.says(chunk(first, seq, 3, part)).is_empty());
        assert_eq!(driven.wrote(), [ack(first, seq)]);
    }
    // One that came before says again what is held, and one past a gap is
    // asked for from the gap on.
    driven.says(chunk(first, 0, 3, text[0]));
    assert_eq!(driven.wrote(), [ack(first, 1)]);
    let heard = driven.says(chunk(second, 1, 2, "x"));
    assert!(heard.is_empty());
    assert_eq!(
        driven.wrote(),
        [json!({"t": "again", "id": second, "seq": 0})]
    );
    let heard = driven.says(chunk(first, 2, 3, text[2]));
    assert!(heard == [answered(first, &json!({"title": "é"}))]);
    assert_eq!(driven.wrote(), [ack(first, 2)]);
    // Nobody waits for it now, so the driver lets it go.
    assert!(driven.says(chunk(first, 1, 3, text[1])).is_empty());
    assert_eq!(driven.wrote(), [ack(first, 2)]);
    driven.flight.forget(second);
    assert!(driven.says(chunk(second, 0, 2, "x")).is_empty());
    assert_eq!(driven.wrote(), [ack(second, 1)]);
    assert!(driven.says(json!({"t": "gone", "id": second})).is_empty());
}

#[test]
fn a_request_fails_as_its_answer_says_or_as_it_does_not() {
    let refused = |code: &str, message: &str| Failed::Refused {
        code: code.to_owned(),
        message: message.to_owned(),
    };
    let boxed = json!({"error": {"code": "dialog", "message": "A box stands.",
                                 "box": {"kind": "confirm", "words": "Leave?"}}});
    for (text, expected) in [
        (
            json!({"error": {"code": "timeout", "message": "Too slow."}}).to_string(),
            refused("timeout", "Too slow."),
        ),
        (
            boxed.to_string(),
            Failed::Box {
                message: "A box stands.".to_owned(),
                kind: "confirm".to_owned(),
                words: "Leave?".to_owned(),
            },
        ),
        (
            json!({"error": {"code": "dialog", "message": "A box stands."}}).to_string(),
            refused("dialog", "A box stands."),
        ),
        ("{\"ok\":".to_owned(), Failed::Lost),
        (json!({"ok": 1}).to_string(), Failed::Lost),
        (
            json!({"error": {"code": 1, "message": ""}}).to_string(),
            Failed::Lost,
        ),
    ] {
        let mut driven = Driven::ready();
        let (id, _) = driven.asks(act());
        assert!(
            driven.says(chunk(id, 0, 1, &text)) == [failed(id, expected)],
            "{text}"
        );
        assert_eq!(driven.wrote(), [ack(id, 0)]);
    }
    let mut driven = Driven::ready();
    let (id, _) = driven.asks(act());
    let heard = driven.says(json!({"t": "gone", "id": id}));
    assert!(heard == [failed(id, Failed::Lost)]);
    // Chunks that do not make one answer make none.
    for (seq, of, part) in [(1, 4, "x"), (1, 3, "")] {
        let (id, _) = driven.asks(act());
        driven.says(chunk(id, 0, 3, "x"));
        driven.wrote();
        let heard = driven.says(chunk(id, seq, of, part));
        assert!(heard == [failed(id, Failed::Lost)]);
        assert_eq!(driven.wrote(), [ack(id, of - 1)]);
    }
}

/// However much a driver says, no more of an answer is kept than one may be.
#[test]
fn an_answer_past_its_bound_is_let_go_of_whole() {
    let mut driven = Driven::ready();
    let (id, _) = driven.asks(act());
    let part = "x".repeat(65_536);
    let last = u64::try_from(MAX_RESPONSE / part.len()).unwrap();
    for seq in 0..last {
        assert!(
            driven.says(chunk(id, seq, last + 1, &part)).is_empty(),
            "{seq}"
        );
    }
    driven.wrote();
    let heard = driven.says(chunk(id, last, last + 1, "x"));
    assert!(heard == [failed(id, Failed::TooLarge)]);
    assert_eq!(driven.wrote(), [ack(id, last)]);
}

/// What a tail lost of an answer is asked for again by its chunks. No
/// request is.
#[test]
fn a_tail_asks_again_for_what_is_missing_and_never_for_the_request() {
    let mut driven = Driven::ready();
    let (first, _) = driven.asks(act());
    let (second, _) = driven.asks(act());
    driven.says(chunk(first, 0, 2, r#"{"ok":"#));
    // Half a frame, which what comes next does not go on with.
    driven
        .flight
        .take(&encode(&chunk(first, 1, 2, "{}}").to_string())[..40]);
    driven.wrote();
    let heard = driven.tail(&[json!({"t": "windows", "names": ["thr"]})]);
    assert!(heard == [Heard::Windows(vec!["thr".to_owned()])]);
    let again = |id: u64, seq: u64| json!({"t": "again", "id": id, "seq": seq});
    let written = [again(first, 1), again(second, 0), json!({"t": "which"})];
    assert_eq!(driven.wrote(), written);
    let heard = driven.says(chunk(first, 1, 2, "{}}"));
    assert!(heard == [answered(first, &json!({}))]);
    let cut = driven.flight.cut();
    assert_eq!(
        (cut.requests, cut.calls, cut.screen),
        (vec![second], vec![], None)
    );
}

#[test]
fn a_put_is_its_manifest_and_its_files_end_to_end() {
    let part = PUT_PART_BYTES;
    let files = [
        ("index.html", part - 1),
        ("empty.css", 0),
        ("a/b.js", part + 2),
    ];
    let mut driven = Driven::ready();
    let (id, written) = driven.asks(Ask::Page(put(&files)));
    let (request, parts) = written.split_first().unwrap();
    let listed: Vec<_> = files
        .iter()
        .map(|(path, size)| json!({"path": path, "type": "text/html", "size": size}))
        .collect();
    let args = json!({"root": "/t/ath/local/page", "entry": "index.html", "files": listed});
    let expected = json!({"t": "req", "id": id, "win": "thr", "op": "page", "args": args, "of": 3});
    assert_eq!(*request, expected);
    let mut bytes = Vec::new();
    for (seq, sent) in parts.iter().enumerate() {
        assert_eq!((&sent["t"], integer(&sent["id"])), (&json!("part"), id));
        assert_eq!(integer(&sent["seq"]), seq as u64);
        let these = case_bytes(sent, "part");
        assert!((1..=part).contains(&these.len()));
        bytes.extend(these);
    }
    assert_eq!(parts.len(), 3);
    let whole = [vec![1; part - 1], vec![3; part + 2]].concat();
    assert!(bytes == whole);
    // Files of nothing have no part to wait for.
    let (_, written) = driven.asks(Ask::Page(put(&[("index.html", 0)])));
    assert_eq!((written.len(), &written[0]["of"]), (1, &json!(0)));
}

#[test]
fn only_a_page_the_driver_takes_is_put() {
    let file = |path: &str, bytes: usize| PutFile {
        path: path.to_owned(),
        content_type: String::new(),
        bytes: vec![0; bytes],
    };
    let of = |root: &str, entry: &str, files: Vec<PutFile>| {
        Put::of(root.to_owned(), entry.to_owned(), files).err()
    };
    let one = || vec![file("a", 1)];
    assert_eq!(of("/t", "a", one()), None);
    for (root, entry, files) in [
        ("t", "a", one()),
        ("/", "a", one()),
        ("/t/", "a", one()),
        ("/t/../u", "a", one()),
        ("/t", "b", one()),
        ("/t", "a", vec![]),
        ("/t", "a", vec![file("a", 1), file("a", 1)]),
        ("/t", "a", vec![file("a", 1), file("/b", 1)]),
        ("/t", "a", vec![file("a", 1), file("../b", 1)]),
        ("/t", "a", vec![file("a", 1), file("b/./c", 1)]),
        ("/t", "a", vec![file("a", 1), file("", 1)]),
    ] {
        assert_eq!(
            of(root, entry, files),
            Some(NotPut::Malformed),
            "{root} {entry}"
        );
    }
    let many = |count: usize| {
        (0..count)
            .map(|at| file(&at.to_string(), 0))
            .collect::<Vec<_>>()
    };
    assert_eq!(of("/t", "0", many(PUT_MAX_FILES)), None);
    assert_eq!(
        of("/t", "0", many(PUT_MAX_FILES + 1)),
        Some(NotPut::TooLarge)
    );
    assert_eq!(of("/t", "a", vec![file("a", PUT_MAX_BYTES)]), None);
    let over = vec![file("a", PUT_MAX_BYTES), file("b", 1)];
    assert_eq!(of("/t", "a", over), Some(NotPut::TooLarge));
}

#[test]
fn a_window_is_made_again_of_the_tabs_it_was_told_with() {
    let told = json!({"t": "tabs", "win": "thr", "tabs": [
        {"url": "https://example.com/?q=a&n=2", "by": "aqua"},
        {"url": "https://example.org/", "by": "person"},
    ], "front": 1});
    let mut driven = Driven::ready();
    let heard = driven.says(told.clone());
    let [Heard::Tabs(tabs)] = &heard[..] else {
        panic!("its tabs are told");
    };
    assert_eq!((tabs.tabs[1].by, tabs.front), (Whose::Person, 1));
    let (_, written) = driven.asks(Ask::Restore(tabs.clone(), None));
    assert_eq!(
        written[0]["args"],
        json!({"tabs": told["tabs"], "front": 1})
    );
    assert_eq!(
        (&written[0]["op"], written[0].get("of")),
        (&json!("restore"), None)
    );
    let (_, written) = driven.asks(Ask::Restore(tabs.clone(), Some(put(&[("index.html", 2)]))));
    assert_eq!((written.len(), &written[0]["of"]), (2, &json!(1)));
    let args = written[0]["args"].as_object().unwrap();
    assert!(args.keys().eq(["entry", "files", "front", "root", "tabs"]));
    let (_, written) = driven.asks(Ask::PutAway);
    let none = Value::Object(serde_json::Map::new());
    assert_eq!(
        (&written[0]["op"], &written[0]["args"]),
        (&json!("putaway"), &none)
    );
}

#[test]
fn a_page_s_call_is_answered_once_and_only_from_a_page_the_home_put_there() {
    let call = |id: u64, win: &str, put: u64| json!({"t": "call", "id": id, "win": win, "put": put, "body": "e30="});
    let called = |id: u64, put: u64| Heard::Called {
        call: id,
        win: "thr".to_owned(),
        put,
        body: b"{}".to_vec(),
    };
    let amiss = |id: u64| Heard::CalledAmiss {
        call: id,
        reads: true,
    };
    let mut driven = shown();
    assert!(driven.says(call(3, "thr", 1)) == [called(3, 1)]);
    // The same call is not another, and neither window nor put is a guess.
    assert!(driven.says(call(3, "thr", 1)).is_empty());
    assert!(driven.says(call(4, "other", 1)) == [amiss(4)]);
    assert!(driven.says(call(5, "thr", 2)) == [amiss(5)]);
    let unread = driven.says(json!({"t": "call", "id": 6}));
    assert!(
        unread
            == [Heard::CalledAmiss {
                call: 6,
                reads: false
            }]
    );
    let frame = driven
        .flight
        .respond(3, 200, "{\"ok\":true}".to_owned())
        .unwrap();
    let answer = json!({"t": "answer", "id": 3, "status": 200, "body": "{\"ok\":true}"});
    assert_eq!(value(&body(&frame)), answer);
    assert_eq!(
        driven.flight.respond(3, 200, String::new()),
        Err(NotSent::Ended)
    );
    assert_eq!(
        driven.flight.tell(3, "ev", Members::new()),
        Err(NotSent::Ended)
    );
    // One too large for a frame is still to be answered.
    let long = "x".repeat(MAX_TO_DRIVER);
    assert_eq!(
        driven.flight.respond(4, 200, long.clone()),
        Err(NotSent::TooLarge)
    );
    let text = [("text".to_owned(), long.as_str().into())];
    let told = driven.flight.tell(4, "ev", Members::from(text));
    assert_eq!(told, Err(NotSent::TooLarge));
    assert!(driven.flight.respond(4, 503, String::new()).is_ok());
    assert!(driven.says(json!({"t": "callend", "id": 5})) == [Heard::CallEnded(5)]);
    assert_eq!(
        driven.flight.respond(5, 200, String::new()),
        Err(NotSent::Ended)
    );
    assert!(driven.says(json!({"t": "callend", "id": 5})).is_empty());

    // A page calls before its request is answered, and the one before it no
    // more once it is.
    let (next, _) = driven.asks(Ask::Page(put(&[("index.html", 1)])));
    assert!(driven.says(call(7, "thr", next)) == [called(7, next)]);
    assert!(driven.says(call(8, "thr", 1)) == [called(8, 1)]);
    driven.says(chunk(next, 0, 1, r#"{"ok":{}}"#));
    assert!(driven.says(call(9, "thr", 1)) == [amiss(9)]);
    assert!(driven.says(call(10, "thr", next)) == [called(10, next)]);
    // One that failed leaves the window as it was.
    let (failing, _) = driven.asks(Ask::Page(put(&[("index.html", 1)])));
    driven.says(chunk(
        failing,
        0,
        1,
        r#"{"error":{"code":"failed","message":"No."}}"#,
    ));
    assert!(driven.says(call(11, "thr", failing)) == [amiss(11)]);
    assert!(driven.says(call(12, "thr", next)) == [called(12, next)]);
    // An action's id is no put's, and a window that went shows none.
    let (acting, _) = driven.asks(act());
    assert!(driven.says(call(13, "thr", acting)) == [amiss(13)]);
    driven.says(json!({"t": "windows", "names": []}));
    assert!(driven.says(call(14, "thr", next)) == [amiss(14)]);
}

fn screen() -> Ask {
    Ask::Screen(Size {
        width: 620,
        height: 522,
    })
}

fn drawn(id: u64, seq: u64, bytes: &[u8]) -> Value {
    json!({"t": "screen", "id": id, "seq": seq, "bytes": prima::b64::encode(bytes)})
}

fn took(id: u64, seq: u64) -> Value {
    json!({"t": "screenack", "id": id, "seq": seq})
}

/// One whose screen is open, and its connection's id.
fn watched() -> (Driven, u64) {
    let mut driven = Driven::ready();
    let (id, written) = driven.asks(screen());
    assert_eq!(written[0]["args"], json!({"width": 620, "height": 522}));
    let heard = driven.says(chunk(id, 0, 1, r#"{"ok":{}}"#));
    assert!(heard == [answered(id, &json!({}))]);
    driven.wrote();
    (driven, id)
}

#[test]
fn the_screen_s_bytes_come_in_order_and_as_fast_as_they_are_taken() {
    let (mut driven, id) = watched();
    let ahead = 64 - SCREEN_IN_FLIGHT;
    for seq in 0..ahead {
        let heard = driven.says(drawn(id, seq, b"RFB"));
        let expected = Heard::Drawn {
            id,
            messages: seq + 1,
            bytes: b"RFB".to_vec(),
        };
        assert!(heard == [expected]);
        assert_eq!(driven.wrote(), [took(id, seq)]);
    }
    // Whoever sees it took none: the driver is told of no more, and sends
    // what may be on its way and nothing past it.
    for seq in ahead..64 {
        driven.says(drawn(id, seq, b"x"));
        assert_eq!(driven.wrote(), [] as [Value; 0]);
    }
    let frame = driven.flight.seen(id, 2).unwrap();
    assert_eq!(value(&body(&frame)), took(id, ahead + 1));
    // It took no more than came, and less than before says nothing.
    assert_eq!(driven.flight.seen(id, 1), None);
    let frame = driven.flight.seen(id, u64::MAX).unwrap();
    assert_eq!(value(&body(&frame)), took(id, 63));
    assert_eq!(driven.flight.seen(id + 1, 1), None);
    let heard = driven.says(json!({"t": "screenend", "id": id}));
    assert!(heard == [Heard::ScreenEnded(id)]);
    assert!(driven.says(drawn(id, 64, b"x")).is_empty());
}

#[test]
fn a_screen_with_a_piece_missing_ends() {
    let long = vec![0; SCREEN_PART_BYTES + 1];
    let ends = |driven: &mut Driven, id: u64, message: Value| {
        driven.wrote();
        assert!(driven.says(message) == [Heard::ScreenEnded(id)]);
        assert_eq!(driven.wrote(), [json!({"t": "screenend", "id": id})]);
        assert_eq!(driven.flight.send(id, vec![1]), Err(NotSent::Ended));
        assert!(driven.says(drawn(id, 0, b"x")).is_empty());
    };
    for (seq, bytes) in [(1, &b"x"[..]), (0, &long[..])] {
        let (mut driven, id) = watched();
        ends(&mut driven, id, drawn(id, seq, bytes));
    }
    let (mut driven, id) = watched();
    driven.says(drawn(id, 0, &long[1..]));
    ends(&mut driven, id, drawn(id, 0, b"x"));
    // More on its way than may be.
    let (mut driven, id) = watched();
    for seq in 0..64 {
        driven.says(drawn(id, seq, b"x"));
    }
    ends(&mut driven, id, drawn(id, 64, b"x"));
    // A tail has a piece missing, whatever of it still reads.
    let (mut driven, id) = watched();
    driven.says(drawn(id, 0, b"x"));
    driven.wrote();
    assert!(driven.tail(&[drawn(id, 1, b"x")]) == [Heard::ScreenEnded(id)]);
    let written = [json!({"t": "screenend", "id": id}), json!({"t": "which"})];
    assert_eq!(driven.wrote(), written);
}

#[test]
fn a_person_s_bytes_go_to_the_screen_a_few_messages_at_once() {
    let (mut driven, id) = watched();
    let sent = |driven: &mut Driven| driven.flight.send(id, b"key".to_vec());
    for seq in 0..SCREEN_IN_FLIGHT {
        let frame = sent(&mut driven).unwrap();
        assert_eq!(value(&body(&frame)), drawn(id, seq, b"key"));
    }
    assert_eq!(sent(&mut driven), Err(NotSent::Full));
    let taken = |messages| Heard::ScreenTook { id, messages };
    assert!(driven.says(took(id, 1)) == [taken(2)]);
    // One it said already, and one it was never sent, say nothing.
    for seq in [0, 1, SCREEN_IN_FLIGHT] {
        assert!(driven.says(took(id, seq)).is_empty());
    }
    let frame = sent(&mut driven).unwrap();
    assert_eq!(value(&body(&frame)), drawn(id, 4, b"key"));
    let whole = vec![1; SCREEN_PART_BYTES];
    let over = [&whole[..], &[1]].concat();
    assert_eq!(driven.flight.send(id, over), Err(NotSent::TooLarge));
    assert!(driven.flight.send(id, whole).is_ok());
    let size = Size {
        width: 990,
        height: 760,
    };
    let frame = driven.flight.resize(id, size.clone()).unwrap();
    let expected = json!({"t": "screensize", "id": id, "width": 990, "height": 760});
    assert_eq!(value(&body(&frame)), expected);
    assert_eq!(driven.flight.resize(id + 1, size), None);
}

/// There is one connection at a time, and what comes of an older one is
/// nobody's.
#[test]
fn another_screen_takes_the_place_of_the_one_before() {
    let (mut driven, old) = watched();
    let (new, _) = driven.asks(screen());
    assert!(driven.says(json!({"t": "screenend", "id": old})).is_empty());
    assert!(driven.says(drawn(old, 0, b"x")).is_empty());
    assert_eq!(driven.flight.send(old, vec![1]), Err(NotSent::Ended));
    // Its bytes may come before its answer, and its answer can be a refusal.
    assert_eq!(driven.says(drawn(new, 0, b"x")).len(), 1);
    let text = json!({"error": {"code": "no_window", "message": "No window."}}).to_string();
    assert_eq!(driven.says(chunk(new, 0, 1, &text)).len(), 1);
    assert_eq!(driven.flight.send(new, vec![1]), Err(NotSent::Ended));
    // Closed before it opened, it waits for no answer.
    let (closed, _) = driven.asks(screen());
    let frame = driven.flight.close_screen(closed).unwrap();
    assert_eq!(
        value(&body(&frame)),
        json!({"t": "screenend", "id": closed})
    );
    assert_eq!(driven.flight.close_screen(closed), None);
    let text = json!({"error": {"code": "ended", "message": "Closed."}}).to_string();
    assert!(driven.says(chunk(closed, 0, 1, &text)).is_empty());
}

/// What a page shows and what a person types is in no log.
#[test]
fn nothing_prints_what_a_frame_says() {
    let typed = json!({"ref": "12", "text": "SAMPLE-ONLY"});
    let ask = Ask::Act(Act::Type, members(&typed));
    let shown = format!("{ask:?} {:?}", Bytes(b"SAMPLE-ONLY".to_vec()));
    assert_eq!(shown, "Ask 11 bytes");
    let tabs = Tabs {
        win: "thr".to_owned(),
        tabs: vec![Tab {
            url: "https://example.org/?key=SAMPLE-ONLY".to_owned(),
            by: Whose::Aqua,
        }],
        front: 0,
    };
    assert_eq!(
        format!("{tabs:?} {:?}", Heard::Tabs(tabs.clone())),
        "Tabs Heard"
    );
}

const TO_HOST: RangeInclusive<usize> = 0..=200;

fn bodies() -> impl Strategy<Value = Vec<String>> {
    let text = prop::collection::vec(any::<char>(), TO_HOST).prop_map(String::from_iter);
    let body = text.prop_map(|text| json!({"t": "screen", "bytes": text}).to_string());
    prop::collection::vec(body, 0..6)
}

/// `stream` in pieces that end at each of `cuts`.
fn pieces<'a>(stream: &'a [u8], cuts: &[prop::sample::Index]) -> Vec<&'a [u8]> {
    let mut at: Vec<_> = cuts.iter().map(|cut| cut.index(stream.len() + 1)).collect();
    at.extend([0, stream.len()]);
    at.sort_unstable();
    at.windows(2)
        .map(|ends| &stream[ends[0]..ends[1]])
        .collect()
}

fn cuts() -> impl Strategy<Value = Vec<prop::sample::Index>> {
    prop::collection::vec(any::<prop::sample::Index>(), 0..12)
}

/// Bytes a frame is made of, so that what nearly is one comes often.
fn nearly() -> impl Strategy<Value = Vec<u8>> {
    let piece = prop_oneof![
        3 => prop::collection::vec(any::<u8>(), 0..40),
        2 => Just(vec![0x1e]),
        2 => Just(b"\x1eB1".to_vec()),
        2 => Just(b"\x1eB100000003".to_vec()),
        2 => bodies().prop_map(|bodies| bodies.iter().flat_map(|body| encode(body)).collect()),
        1 => bodies().prop_map(|bodies| {
            let mut frames: Vec<u8> = bodies.iter().flat_map(|body| encode(body)).collect();
            frames.truncate(frames.len() / 2);
            frames
        }),
    ];
    prop::collection::vec(piece, 0..8).prop_map(|pieces| pieces.concat())
}

proptest! {
    /// Whole frames are read whole however the stream is cut, and after
    /// whatever it was cut out of.
    #[test]
    fn any_split_of_a_stream_reads_the_same(
        bodies in bodies(),
        before in prop::collection::vec(any::<u8>().prop_filter("no start", |it| *it != 0x1e), 0..60),
        cuts in cuts(),
    ) {
        let frames = bodies.iter().flat_map(|body| encode(body));
        let stream: Vec<u8> = before.into_iter().chain(frames).collect();
        let mut decoder = Decoder::new(MAX_TO_HOST);
        let mut read = Vec::new();
        for piece in pieces(&stream, &cuts) {
            read.extend(decoder.feed(piece));
        }
        let expected: Vec<_> = bodies.into_iter().map(String::into_bytes).collect();
        prop_assert_eq!(read, expected);
        prop_assert!(decoder.held().is_empty());
    }

    /// Any bytes at all read the same however they are cut, and what is
    /// held of them is never more than one frame.
    #[test]
    fn any_bytes_read_the_same_however_they_are_cut(stream in nearly(), cuts in cuts()) {
        let max = 256;
        let mut whole = Decoder::new(max);
        let expected = whole.feed(&stream);
        let mut decoder = Decoder::new(max);
        let mut read = Vec::new();
        for piece in pieces(&stream, &cuts) {
            read.extend(decoder.feed(piece));
            prop_assert!(decoder.held().len() <= 27 + max);
        }
        prop_assert_eq!(read, expected);
        prop_assert_eq!(decoder.held(), whole.held());
    }

    /// No driver, whatever it says and in whatever order, does more than end
    /// what it is part of.
    #[test]
    fn a_driver_can_say_anything(
        says in prop::collection::vec((0..16_usize, 0..6_u64, 0..6_u64, 0..4_u64), 0..40),
        noise in nearly(),
    ) {
        let mut driven = Driven::ready();
        let mut open = std::collections::BTreeSet::new();
        for ask in [act(), Ask::Page(put(&[("index.html", 3)])), screen(), act()] {
            open.insert(driven.asks(ask).0);
        }
        for (which, id, seq, of) in says {
            let message = match which {
                0..=5 => chunk(id, seq, of, "x"),
                6..=8 => drawn(id, seq, b"x"),
                9 => took(id, seq),
                10 => json!({"t": "gone", "id": id}),
                11 => json!({"t": "screenend", "id": id}),
                12 => json!({"t": "call", "id": id, "win": "thr", "put": seq, "body": ""}),
                13 => json!({"t": "callend", "id": id}),
                14 => json!({"t": "windows", "names": ["thr"]}),
                _ => json!({"t": "hello", "v": of, "chunk": 1, "keep_ms": 1}),
            };
            for heard in driven.says(message) {
                // Each request is answered once.
                if let Heard::Answered { id, .. } = heard {
                    prop_assert!(open.remove(&id));
                }
            }
        }
        driven.flight.take(&noise);
        let waiting = driven.flight.cut().requests;
        prop_assert!(waiting.iter().all(|id| open.contains(id)));
    }
}
