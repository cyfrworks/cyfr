// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The runner's wires held to the vector files Prima's own tests read
//! (`contracts/vectors`): each bound the crate holds is the vector's, and
//! every case of each section the crate reads runs through the crate's
//! public entry points.
//!
//! - `runner_control.json`: every frame encodes to its line and decodes
//!   back, every refusal is refused with its reason, and every
//!   environment reads as its runner or is refused naming its variable;
//!   the runner's events' budget is the one the service forwards within.
//! - `runner_relay.json`: the runner's half of the exchange, each frame it
//!   sends encoded to exactly its bytes and each the service sends decoded,
//!   and every refusal the runner receives.
//! - `worker_auth.json`: a host call's canonical string, header and sealed
//!   body and answer, and every assignment read.
//! - `host_api.json`: the callbacks' retry classes and timeouts, every
//!   call a runner makes as it crosses, its question calls among them, and
//!   every answer outcome.
//! - `wire_json.json`: the one JSON reader's documents, read and refused
//!   as Prima's reader reads and refuses them, an integer's bound among
//!   them.
//! - `guest_error.json`: the types each import answers a guest, exactly.

use std::collections::{BTreeMap, BTreeSet};
use std::ffi::OsString;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use prima::b64;
use prima::digest::Digest;
use prima::json::MAX_INTEGER_CHARS;
use prima::locus::envelope::{self, MAX_ARGUMENT_DEPTH, Retry};
use prima::locus::host_api::{self, CallFields, Callback, Half};
use prima::locus::worker::{
    ASSIGNMENT_VERSION, Assignment, Attempt, AttemptKeys, MAX_LIBRARIES, MAX_NEEDS, Token,
    TokenRefusal, open_attempt_keys,
};
use prima::mac::{Key, key_from_lower_hex, key_to_hex};
use prima::seal::Unsealable;
use serde_json::{Map, Value};
use zeroize::Zeroizing;

use cyfr_runner::control::{self, Environment, EnvironmentRefusal, Message, Relay};
use cyfr_runner::host::{self, Caller, Keyed, Outcome, Place, Post, Reached, Reading};
use cyfr_runner::imports::http::{Origin, Url};
use cyfr_runner::recipient::{Recipient, Unopened};
use cyfr_runner::relay::{self, Channel, Incoming, Outgoing};
use cyfr_runner::wire;

fn fixture(name: &str) -> Value {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../contracts/vectors")
        .join(name);
    let text = std::fs::read_to_string(&path)
        .unwrap_or_else(|error| panic!("{}: {error}", path.display()));
    serde_json::from_str(&text).unwrap_or_else(|error| panic!("{}: {error}", path.display()))
}

/// The cases of the section `name`, which a renamed or emptied section
/// fails.
fn cases<'a>(section: &'a Value, name: &str) -> &'a Vec<Value> {
    let cases = section
        .as_array()
        .unwrap_or_else(|| panic!("the vectors have no section {name}"));
    assert!(!cases.is_empty(), "the vectors' section {name} is empty");
    cases
}

fn s(value: &Value) -> &str {
    value
        .as_str()
        .unwrap_or_else(|| panic!("not text: {value}"))
}

fn n(value: &Value) -> u64 {
    value
        .as_u64()
        .unwrap_or_else(|| panic!("not a count: {value}"))
}

fn key(hex: &Value) -> Key {
    key_from_lower_hex(s(hex)).expect("a 64-digit key")
}

/// The callbacks a runner makes itself, in the host API's order.
fn runners() -> impl Iterator<Item = Callback> {
    Callback::ALL.into_iter().filter(|op| host::is_runners(*op))
}

/// The callback of `name`, or none for a call no runner makes.
fn named(name: &str) -> Option<Callback> {
    runners().find(|op| op.name() == name)
}

/// The assignment `token` carries, its MAC unchecked.
fn assignment(token: &str) -> Result<Assignment, TokenRefusal> {
    Assignment::read(&Token::from_wire(token.to_owned()))
}

/// `value` as a guest's document.
fn document(value: &Value) -> wire::Document {
    wire::Document::of(&value.to_string()).expect("a document")
}

/// What a close says, as it is written.
fn as_written(closing: &cyfr_runner::attempt::Closing) -> Value {
    serde_json::to_value(closing).expect("JSON")
}

/// A document Prima read, as this file's reader holds one.
fn as_json(value: &prima::json::Value) -> Value {
    serde_json::from_str(&prima::json::write(value)).expect("JSON")
}

/// The bytes of a vector's hex text.
fn unhex(hex: &Value) -> Vec<u8> {
    let text = s(hex);
    (0..text.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&text[i..i + 2], 16).expect("hex"))
        .collect()
}

/// A vector's IV, as its hex text spells it.
fn iv(hex: &Value) -> [u8; 12] {
    unhex(hex).try_into().expect("a 12-byte IV")
}

fn attempt(value: &Value) -> Attempt {
    Attempt {
        athanor_id: s(&value["athanor_id"]).to_owned(),
        execution_id: s(&value["execution_id"]).to_owned(),
        attempt: s(&value["attempt"]).to_owned(),
        fence: n(&value["fence"]),
        generation: n(&value["generation"]),
        service: s(&value["service"]).to_owned(),
    }
}

// ============================================================================
// runner_control.json
// ============================================================================

/// A message as the vectors write one: its type and fields, `input` as
/// text and each key in hex.
fn message_json(message: &Message) -> Value {
    let mut object = Map::new();
    let mut put = |name: &str, value: Value| {
        object.insert(name.to_owned(), value);
    };
    match message {
        Message::Assign {
            assignment,
            input,
            keyed,
        } => {
            put("type", "assign".into());
            put("assignment", assignment.as_str().into());
            put(
                "input",
                String::from_utf8(input.to_vec())
                    .expect("text input")
                    .into(),
            );
            let a = &keyed.attempt;
            let attempt = serde_json::json!({
                "athanor_id": a.athanor_id, "execution_id": a.execution_id, "attempt": a.attempt,
                "fence": a.fence, "generation": a.generation, "service": a.service,
            });
            put(
                "keys",
                serde_json::json!({
                    "attempt": attempt,
                    "call": key_to_hex(&keyed.keys.call).as_str(),
                    "seal": key_to_hex(&keyed.keys.seal).as_str(),
                }),
            );
        }
        Message::CancelChild { execution_id } => {
            put("type", "cancel_child".into());
            put("execution_id", execution_id.as_str().into());
        }
        Message::Vouched {
            execution_id,
            attempt,
            signature,
        } => {
            put("type", "vouched".into());
            put("execution_id", execution_id.as_str().into());
            put("attempt", attempt.as_str().into());
            put("signature", signature.as_str().into());
        }
        Message::Recipient {
            execution_id,
            attempt,
            public_key,
        } => {
            put("type", "recipient".into());
            put("execution_id", execution_id.as_str().into());
            put("attempt", attempt.as_str().into());
            put("public_key", public_key.as_str().into());
        }
        Message::Child {
            execution_id,
            attempt,
        } => {
            put("type", "child".into());
            put("execution_id", execution_id.as_str().into());
            put("attempt", attempt.as_str().into());
        }
        Message::Complete {
            execution_id,
            clean,
        } => {
            put("type", "complete".into());
            put("execution_id", execution_id.as_str().into());
            put("clean", (*clean).into());
        }
        Message::Exit { runner, open } => {
            put("type", "exit".into());
            put("runner", runner.as_str().into());
            put(
                "open",
                open.iter().map(|a| Value::from(a.as_str())).collect(),
            );
        }
        Message::Event(event) => {
            put("type", "event".into());
            put("name", event.name.into());
            let measurements: Map<String, Value> = event
                .measurements
                .iter()
                .map(|(name, value)| ((*name).to_owned(), Value::from(*value)))
                .collect();
            put("measurements", Value::Object(measurements));
            let metadata: Map<String, Value> = event
                .metadata
                .iter()
                .map(|(name, value)| {
                    let value = match value {
                        control::Meta::Text(text) => Value::from(text.as_str()),
                        control::Meta::Integer(integer) => Value::from(*integer),
                    };
                    ((*name).to_owned(), value)
                })
                .collect();
            put("metadata", Value::Object(metadata));
        }
    }
    Value::Object(object)
}

/// An event as the vectors write one, its members in the roster's order.
fn event_from(json: &Value) -> control::Event {
    let (name, measured, described) = control::EVENTS
        .iter()
        .find(|(name, _, _)| *name == s(&json["name"]))
        .unwrap_or_else(|| panic!("no event {}", json["name"]));
    control::Event {
        name,
        measurements: measured
            .iter()
            .map(|field| (*field, n(&json["measurements"][field])))
            .collect(),
        metadata: described
            .iter()
            .map(|(field, _)| {
                let value = match &json["metadata"][field] {
                    Value::String(text) => control::Meta::Text(text.clone()),
                    number => control::Meta::Integer(n(number)),
                };
                (*field, value)
            })
            .collect(),
    }
}

fn message_from(json: &Value) -> Message {
    match s(&json["type"]) {
        "assign" => Message::Assign {
            assignment: Token::from_wire(s(&json["assignment"]).to_owned()),
            input: Zeroizing::new(s(&json["input"]).as_bytes().to_vec()),
            keyed: Keyed {
                attempt: attempt(&json["keys"]["attempt"]),
                keys: Arc::new(AttemptKeys {
                    call: key(&json["keys"]["call"]),
                    seal: key(&json["keys"]["seal"]),
                }),
            },
        },
        "cancel_child" => Message::CancelChild {
            execution_id: s(&json["execution_id"]).to_owned(),
        },
        "vouched" => Message::Vouched {
            execution_id: s(&json["execution_id"]).to_owned(),
            attempt: s(&json["attempt"]).to_owned(),
            signature: s(&json["signature"]).to_owned(),
        },
        "recipient" => Message::Recipient {
            execution_id: s(&json["execution_id"]).to_owned(),
            attempt: s(&json["attempt"]).to_owned(),
            public_key: s(&json["public_key"]).to_owned(),
        },
        "child" => Message::Child {
            execution_id: s(&json["execution_id"]).to_owned(),
            attempt: s(&json["attempt"]).to_owned(),
        },
        "complete" => Message::Complete {
            execution_id: s(&json["execution_id"]).to_owned(),
            clean: json["clean"].as_bool().expect("a boolean"),
        },
        "exit" => Message::Exit {
            runner: s(&json["runner"]).to_owned(),
            open: json["open"]
                .as_array()
                .expect("a list")
                .iter()
                .map(|a| s(a).to_owned())
                .collect(),
        },
        "event" => Message::Event(event_from(json)),
        other => panic!("no message type {other}"),
    }
}

fn control_line(case: &Value) -> Vec<u8> {
    if let Some(line) = case.get("line") {
        return s(line).as_bytes().to_vec();
    }
    let fill = &case["repeated_line"];
    let line = format!(
        "{}{}{}",
        s(&fill["prefix"]),
        s(&fill["repeat"]).repeat(n(&fill["times"]) as usize),
        s(&fill["suffix"])
    );
    if let Some(bytes) = case.get("line_bytes") {
        assert_eq!(line.len() as u64, n(bytes), "{}", s(&case["why"]));
    }
    line.into_bytes()
}

fn control_refusal(case: &Value) -> control::Refusal {
    let field = || s(&case["field"]).to_owned();
    match s(&case["reason"]) {
        "oversize_line" => control::Refusal::OversizeLine,
        "malformed" => control::Refusal::Malformed,
        "bad_version" => control::Refusal::BadVersion,
        "unknown_type" => control::Refusal::UnknownType,
        "unknown_field" => control::Refusal::UnknownField(field()),
        "missing_field" => control::Refusal::MissingField(field()),
        "wrong_type" => control::Refusal::WrongType(field()),
        "invalid_field" => control::Refusal::InvalidField(field()),
        "oversize" => control::Refusal::Oversize(field()),
        other => panic!("no control refusal {other}"),
    }
}

#[test]
fn control_bounds_are_the_vectors() {
    let v = fixture("runner_control.json");
    assert_eq!(control::VERSION, n(&v["version"]));
    assert_eq!(control::MAX_LINE_BYTES as u64, n(&v["max_line_bytes"]));
    assert_eq!(control::MAX_INPUT_BYTES as u64, n(&v["max_input_bytes"]));
    assert_eq!(control::MAX_OPEN as u64, n(&v["max_open"]));
}

#[test]
fn control_every_valid_frame_encodes_to_its_line_and_decodes_back() {
    let v = fixture("runner_control.json");
    let valid = cases(&v["valid"], "valid");
    assert!(valid.len() >= 6, "{} valid frames", valid.len());
    for case in valid {
        let why = s(&case["why"]);
        let line = s(&case["line"]);
        let message = message_from(&case["message"]);
        let mut expected = line.as_bytes().to_vec();
        expected.push(b'\n');
        let encoded = control::encode(&message).expect(why);
        assert_eq!(
            String::from_utf8_lossy(&encoded),
            String::from_utf8_lossy(&expected),
            "{why}"
        );
        for bytes in [line.as_bytes().to_vec(), expected.clone()] {
            let decoded =
                control::decode(&bytes).unwrap_or_else(|refusal| panic!("{why}: {refusal:?}"));
            assert_eq!(message_json(&decoded), case["message"], "{why}");
        }
    }
}

#[test]
fn control_every_invalid_line_is_refused_with_its_reason() {
    let v = fixture("runner_control.json");
    let invalid = cases(&v["invalid"], "invalid");
    assert!(invalid.len() >= 64, "{} invalid frames", invalid.len());
    for case in invalid {
        let why = s(&case["why"]);
        assert_eq!(
            control::decode(&control_line(case)).err(),
            Some(control_refusal(case)),
            "{why}"
        );
    }
}

#[test]
fn control_every_decode_only_line_decodes_to_its_message() {
    let v = fixture("runner_control.json");
    for case in cases(&v["decode_only"], "decode_only") {
        let why = s(&case["why"]);
        let line = control_line(case);
        let decoded = control::decode(&line).unwrap_or_else(|refusal| panic!("{why}: {refusal:?}"));
        assert_eq!(message_json(&decoded), case["message"], "{why}");
        let encoded = control::encode(&message_from(&case["message"])).expect(why);
        assert_ne!(
            encoded[..encoded.len() - 1],
            line[..],
            "{why}: the encoder writes it so"
        );
    }
}

/// A roster member's type as the vectors write it.
fn field_json(field: control::Field) -> Value {
    let words = |words: &[&str]| {
        words
            .iter()
            .map(|word| Value::from(*word))
            .collect::<Value>()
    };
    match field {
        control::Field::Text => serde_json::json!({"type": "string"}),
        control::Field::Words(set) => serde_json::json!({"one_of": words(set)}),
        control::Field::StatusOrWords(set) => {
            serde_json::json!({"one_of": words(set), "or": "http_status"})
        }
    }
}

#[test]
fn control_events_roster_and_bounds_are_the_vectors() {
    let v = fixture("runner_control.json");
    let events = &v["events"];
    assert_eq!(
        control::MAX_EVENT_LINE_BYTES as u64,
        n(&events["max_line_bytes"])
    );
    assert_eq!(
        control::MAX_EVENT_STRING_BYTES as u64,
        n(&events["max_string_bytes"])
    );
    let roster: Vec<Value> = control::EVENTS
        .iter()
        .map(|(name, measured, described)| {
            let measurements: Map<String, Value> = measured
                .iter()
                .map(|field| ((*field).to_owned(), serde_json::json!({"type": "integer"})))
                .collect();
            let metadata: Map<String, Value> = described
                .iter()
                .map(|(field, kind)| ((*field).to_owned(), field_json(*kind)))
                .collect();
            serde_json::json!({"name": name, "measurements": measurements, "metadata": metadata})
        })
        .collect();
    assert_eq!(&roster, cases(&events["roster"], "roster"));
    // The members' order is the lines': each valid event encodes to its line.
}

/// One event of the roster's, as a guest's call causes it.
fn awaited() -> control::Event {
    control::Event {
        name: "invoke.run",
        measurements: vec![("duration_ms", 0)],
        metadata: vec![("parent_execution_id", control::Meta::text("exec_1"))],
    }
}

#[tokio::test(start_paused = true)]
async fn control_the_runners_events_budget_is_the_vectors_spent_before_a_line_is_written() {
    let v = fixture("runner_control.json");
    let budget = &v["events"]["budget"];
    let (burst, per_second) = (n(&budget["burst"]), n(&budget["per_second"]));
    assert_eq!(u64::from(control::EVENT_BURST), burst);
    assert_eq!(u64::from(control::EVENTS_PER_SECOND), per_second);
    let (mut lines, written) = tokio::io::duplex(1 << 24);
    let writer = control::Writer::start(written);
    // Its clones are the attempts' writers: they share the one budget.
    let other = writer.clone();
    let mut sent = 0u64;
    let mut refused = 0u64;
    for round in 0..(2 * burst) {
        let writer = if round % 2 == 0 { &writer } else { &other };
        match writer.event(awaited()).await {
            Ok(()) => sent += 1,
            Err(control::Unwritten::OverBudget) => refused += 1,
            Err(other) => panic!("{other:?}"),
        }
    }
    assert_eq!(
        (sent, refused),
        (burst, burst),
        "a burst at once, and nothing past it"
    );
    // A second regains `per_second`, and never more than the burst.
    tokio::time::advance(Duration::from_secs(1)).await;
    let mut regained = 0u64;
    while writer.event(awaited()).await.is_ok() {
        regained += 1;
    }
    assert_eq!(regained, per_second);
    tokio::time::advance(Duration::from_secs(60)).await;
    let mut refilled = 0u64;
    while writer.event(awaited()).await.is_ok() {
        refilled += 1;
    }
    assert_eq!(refilled, burst);
    // An event past the budget writes no line: the service reads exactly
    // the events the budget held.
    drop((writer, other));
    let mut read = Vec::new();
    tokio::io::AsyncReadExt::read_to_end(&mut lines, &mut read)
        .await
        .expect("the lines");
    let events = read
        .split(|byte| *byte == b'\n')
        .filter(|line| !line.is_empty())
        .count() as u64;
    assert_eq!(events, burst + per_second + burst);
}

#[test]
fn control_every_valid_event_encodes_to_its_line_and_decodes_back() {
    let v = fixture("runner_control.json");
    for case in cases(&v["events"]["valid"], "events.valid") {
        let why = s(&case["why"]);
        let line = s(&case["line"]);
        let message = message_from(&case["message"]);
        let encoded = control::encode(&message).expect(why);
        assert_eq!(String::from_utf8_lossy(&encoded), line, "{why}");
        let decoded =
            control::decode(line.as_bytes()).unwrap_or_else(|refusal| panic!("{why}: {refusal:?}"));
        assert_eq!(message_json(&decoded), case["message"], "{why}");
    }
}

#[test]
fn control_every_invalid_event_line_is_refused_with_its_reason() {
    let v = fixture("runner_control.json");
    for case in cases(&v["events"]["invalid"], "events.invalid") {
        let why = s(&case["why"]);
        assert_eq!(
            control::decode(&control_line(case)).err(),
            Some(control_refusal(&case["refusal"])),
            "{why}"
        );
    }
}

#[test]
fn control_an_events_long_strings_are_cut_on_a_character_boundary() {
    let v = fixture("runner_control.json");
    for case in cases(&v["events"]["cut"], "events.cut") {
        let why = s(&case["why"]);
        let encoded = control::encode(&message_from(&case["message"])).expect(why);
        assert_eq!(String::from_utf8_lossy(&encoded), s(&case["line"]), "{why}");
    }
}

#[test]
fn control_an_event_no_line_carries_is_not_written() {
    let v = fixture("runner_control.json");
    let unwritten = cases(&v["events"]["unwritten"], "events.unwritten");
    assert!(!unwritten.is_empty());
    for case in unwritten {
        let why = s(&case["why"]);
        assert!(
            control::encode(&message_from(&case["message"])).is_err(),
            "{why}"
        );
    }
}

// A guest shapes an event's strings: a host name, a method, an action.
// Whatever their length and their characters (control bytes
// and quotes the line escapes, characters of every width), the runner
// writes a line its decoder, held to the same vectors as the service's,
// reads back with each string cut on a character boundary, or writes
// none: never one the service refuses.
#[test]
fn control_any_guest_shaped_event_is_written_as_a_line_its_reader_reads_or_not_at_all() {
    const PIECES: &[&str] = &[
        "a",
        "Z",
        "0",
        ".",
        "-",
        " ",
        "\"",
        "\\",
        "/",
        "\u{1}",
        "\u{1f}",
        "\u{7f}",
        "\n",
        "\t",
        "é",
        "€",
        "𝄞",
        "\u{2028}",
        "\u{fffd}",
        "\u{10ffff}",
    ];
    let mut state: u64 = 0x9e37_79b9_7f4a_7c15;
    let mut next = move |bound: u64| {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        state % bound
    };
    let text = |next: &mut dyn FnMut(u64) -> u64| -> String {
        let pieces = next(700);
        (0..pieces)
            .map(|_| PIECES[next(PIECES.len() as u64) as usize])
            .collect()
    };
    let mut written = 0;
    for round in 0..600 {
        // Every fifth round's strings are control bytes alone, six bytes
        // each on the line: an http.request of them spans past the line's
        // bound, and must not be written.
        let text = |next: &mut dyn FnMut(u64) -> u64| -> String {
            if round % 5 == 0 {
                "\u{1}".repeat(300)
            } else {
                text(next)
            }
        };
        let (name, metadata) = match round % 2 {
            0 => (
                "http.request",
                vec![
                    ("entry_ref", control::Meta::Text(text(&mut next))),
                    ("method", control::Meta::Text(text(&mut next))),
                    ("hostname", control::Meta::Text(text(&mut next))),
                    ("status", control::Meta::Integer(100 + next(500))),
                ],
            ),
            _ => (
                "storage.call",
                vec![
                    ("entry_ref", control::Meta::Text(text(&mut next))),
                    ("action", control::Meta::Text(text(&mut next))),
                    (
                        "status",
                        control::Meta::text(if round % 4 == 1 { "ok" } else { "error" }),
                    ),
                ],
            ),
        };
        let measurements = if name == "http.request" {
            vec![("duration_ms", 1), ("system_time", 1_795_770_665_819_204)]
        } else {
            vec![("duration_ms", 1)]
        };
        let event = control::Event {
            name,
            measurements,
            metadata: metadata.clone(),
        };
        let Ok(line) = control::encode(&Message::Event(event)) else {
            continue;
        };
        written += 1;
        assert!(
            line.len() <= control::MAX_EVENT_LINE_BYTES + 1,
            "round {round}"
        );
        let Ok(Message::Event(read)) = control::decode(&line) else {
            panic!("round {round}: the runner wrote a line its reader refuses");
        };
        for ((member, sent), (_, held)) in metadata.iter().zip(read.metadata.iter()) {
            if let (control::Meta::Text(sent), control::Meta::Text(held)) = (sent, held) {
                assert_eq!(held.as_str(), control::cut(sent), "round {round}: {member}");
            }
        }
    }
    assert!(
        written > 300,
        "only {written} of 600 shaped events were written"
    );
    assert!(
        written < 600,
        "every shaped event was written, the long ones too"
    );
}

fn environment(value: &Value) -> Vec<(OsString, OsString)> {
    value
        .as_object()
        .expect("an environment")
        .iter()
        .map(|(k, v)| (OsString::from(k), OsString::from(s(v))))
        .collect()
}

fn runner_json(read: &Environment) -> Value {
    let relay = match &read.relay {
        Relay::Fd(fd) => serde_json::json!({ "fd": fd }),
        Relay::Socket(path) => serde_json::json!({ "socket": path }),
    };
    serde_json::json!({
        "runner_id": read.runner_id, "service_id": read.service_id, "boot": read.boot,
        "control_fd": read.control_fd, "relay": relay,
    })
}

#[test]
fn control_every_environment_reads_as_its_runner_or_is_refused_naming_its_variable() {
    let v = fixture("runner_control.json");
    let env = &v["environment"];
    let names = [control::RUNNER_ID, control::SERVICE_ID, control::BOOT_ID];

    // What the service writes starts the runner it names.
    let written = &env["written"];
    let read =
        Environment::read(environment(&written["environment"])).expect("the written environment");
    let settings = &written["settings"];
    assert_eq!(read.runner_id, s(&settings["runner_id"]));
    assert_eq!(read.service_id, s(&settings["service_id"]));
    assert_eq!(read.boot, s(&settings["boot"]));
    assert_eq!(
        (read.control_fd, &read.relay),
        (control::DEFAULT_CONTROL_FD, &Relay::Fd(control::RELAY_FD))
    );

    for case in cases(&env["valid"], "valid") {
        let why = s(&case["why"]);
        let read = Environment::read(environment(&case["environment"]))
            .unwrap_or_else(|r| panic!("{why}: {r}"));
        assert_eq!(runner_json(&read), case["runner"], "{why}");
    }

    let invalid = cases(&env["invalid"], "invalid");
    assert!(
        invalid.len() >= 19,
        "{} invalid environments",
        invalid.len()
    );
    for case in invalid {
        let why = s(&case["why"]);
        let name = s(&case["name"]);
        assert!(
            names.contains(&name) || [control::CONTROL_FD, control::RELAY_SOCKET].contains(&name),
            "{why}: {name}"
        );
        let refused = match Environment::read(environment(&case["environment"])) {
            Err(EnvironmentRefusal::Missing(variable)) => ("missing", variable),
            Err(EnvironmentRefusal::Malformed(variable)) => ("malformed", variable),
            Ok(read) => panic!("{why}: read as {read:?}"),
        };
        assert_eq!(refused, (s(&case["reason"]), name), "{why}");
    }
}

// ============================================================================
// runner_relay.json
// ============================================================================

fn relay_json(case: &Value) -> String {
    if let Some(json) = case.get("json") {
        return s(json).to_owned();
    }
    let fill = &case["json_fill"];
    format!(
        "{}{}{}",
        s(&fill["prefix"]),
        s(&fill["repeat"]).repeat(n(&fill["times"]) as usize),
        s(&fill["suffix"])
    )
}

fn relay_bytes(case: &Value) -> Vec<u8> {
    if let Some(hex) = case.get("encoded_hex") {
        let hex = s(hex);
        return (0..hex.len())
            .step_by(2)
            .map(|i| u8::from_str_radix(&hex[i..i + 2], 16).expect("hex"))
            .collect();
    }
    let json = relay_json(case);
    let mut bytes = (json.len() as u32).to_be_bytes().to_vec();
    bytes.extend_from_slice(json.as_bytes());
    bytes
}

fn body(value: &Value) -> Vec<u8> {
    b64::decode_carried(s(value)).expect("base64")
}

fn headers(value: &Value) -> Vec<relay::Header> {
    value
        .as_array()
        .expect("headers")
        .iter()
        .map(|pair| (s(&pair[0]).to_owned(), s(&pair[1]).to_owned()))
        .collect()
}

fn status(value: &Value) -> Option<u16> {
    value
        .as_u64()
        .map(|status| u16::try_from(status).expect("a status"))
}

/// The frame a runner sends, as a vector's JSON spells it.
fn outgoing(frame: &Value) -> Outgoing {
    let attempt = s(&frame["attempt"]).to_owned();
    match s(&frame["kind"]) {
        "host_call" => Outgoing::HostCall {
            attempt,
            op: named(s(&frame["op"])).expect("a runner's op"),
            header: s(&frame["header"]).to_owned(),
            body: body(&frame["body"]),
        },
        "fetch" if frame.get("pin").is_some() => Outgoing::PinnedFetch {
            attempt,
            pin: s(&frame["pin"]).to_owned(),
            method: s(&frame["method"]).to_owned(),
            path: s(&frame["path"]).to_owned(),
            headers: headers(&frame["headers"]),
            left: n(&frame["left"]) as usize,
            body: body(&frame["body"]),
        },
        "fetch_body" => Outgoing::FetchBody {
            attempt,
            re: n(&frame["re"]),
            left: n(&frame["left"]) as usize,
            body: body(&frame["body"]),
        },
        "fetch" => Outgoing::AttachedFetch {
            attempt,
            call_id: s(&frame["call_id"]).to_owned(),
            ask_no: n(&frame["ask_no"]),
            connection: s(&frame["connection"]).to_owned(),
            purpose: s(&frame["purpose"]).to_owned(),
            method: s(&frame["method"]).to_owned(),
            url: s(&frame["url"]).to_owned(),
            headers: headers(&frame["headers"]),
            body: body(&frame["body"]),
        },
        "credit" => Outgoing::Credit {
            attempt,
            re: n(&frame["re"]),
            bytes: n(&frame["bytes"]),
        },
        "close" => Outgoing::Close {
            attempt,
            reason: s(&frame["reason"]).to_owned(),
        },
        other => panic!("a runner sends no {other}"),
    }
}

/// The frame a runner receives, as a vector's JSON spells it.
fn incoming(frame: &Value) -> Incoming {
    let attempt = s(&frame["attempt"]).to_owned();
    let seq = n(&frame["seq"]);
    match s(&frame["kind"]) {
        "host_answer" => Incoming::HostAnswer {
            attempt,
            seq,
            re: n(&frame["re"]),
            status: status(&frame["status"]),
            left: n(&frame["left"]) as usize,
            body: body(&frame["body"]),
        },
        "fetch_chunk" => Incoming::FetchChunk {
            attempt,
            seq,
            re: n(&frame["re"]),
            status: status(&frame["status"]),
            headers: (!frame["headers"].is_null()).then(|| headers(&frame["headers"])),
            body: body(&frame["body"]),
        },
        "fetch_more" => Incoming::FetchMore {
            attempt,
            seq,
            re: n(&frame["re"]),
        },
        "fetch_end" => Incoming::FetchEnd {
            attempt,
            seq,
            re: n(&frame["re"]),
            error: frame["error"].as_str().map(str::to_owned),
        },
        "attached_frame" => Incoming::AttachedFrame {
            attempt,
            seq,
            re: n(&frame["re"]),
            left: n(&frame["left"]) as usize,
            frame: body(&frame["frame"]),
        },
        "attached_refusal" => Incoming::AttachedRefusal {
            attempt,
            seq,
            re: n(&frame["re"]),
            header: frame["header"].as_str().map(str::to_owned),
            left: n(&frame["left"]) as usize,
            body: body(&frame["body"]),
        },
        "close" => Incoming::Close {
            attempt,
            seq,
            reason: s(&frame["reason"]).to_owned(),
        },
        other => panic!("a runner receives no {other}"),
    }
}

fn relay_refusal(case: &Value) -> relay::Refusal {
    let field = || s(&case["field"]).to_owned();
    match s(&case["reason"]) {
        "frame_too_large" => relay::Refusal::FrameTooLarge,
        "malformed" => relay::Refusal::Malformed,
        "bad_version" => relay::Refusal::BadVersion,
        "unknown_kind" => relay::Refusal::UnknownKind,
        "wrong_direction" => relay::Refusal::WrongDirection,
        "unknown_field" => relay::Refusal::UnknownField(field()),
        "missing_field" => relay::Refusal::MissingField(field()),
        "wrong_type" => relay::Refusal::WrongType(field()),
        "invalid_field" => relay::Refusal::InvalidField(field()),
        "body_too_large" => relay::Refusal::BodyTooLarge,
        "out_of_order" => relay::Refusal::OutOfOrder,
        "unknown_attempt" => relay::Refusal::UnknownAttempt,
        "unknown_reference" => relay::Refusal::UnknownReference,
        "wrong_answer" => relay::Refusal::WrongAnswer,
        "credit_exceeded" => relay::Refusal::CreditExceeded,
        other => panic!("no relay refusal {other}"),
    }
}

/// The runner's channel after the exchange's first `count` frames: each it
/// sends encoded to exactly the vector's bytes, each it receives decoded
/// to the vector's frame.
fn play(v: &Value, count: usize) -> Channel {
    let mut channel = Channel::new(s(&v["attempt"])).expect("the vectors' attempt");
    for case in cases(&v["exchange"], "exchange").iter().take(count) {
        let why = s(&case["why"]);
        let bytes = relay_bytes(case);
        if let Some(digest) = case.get("encoded_sha256") {
            assert_eq!(Digest::of(&bytes).hex(), s(digest), "{why}");
        }
        let frame: Value = serde_json::from_str(&relay_json(case)).expect("JSON");
        match s(&case["from"]) {
            "runner" => {
                // The length, then the JSON as text, so a difference reads.
                let encoded = channel.encode(&outgoing(&frame)).expect(why);
                let spelled = |bytes: &[u8]| {
                    (
                        bytes[..4].to_vec(),
                        String::from_utf8_lossy(&bytes[4..]).into_owned(),
                    )
                };
                assert_eq!(spelled(&encoded), spelled(&bytes), "{why}");
            }
            _service => {
                let (frames, used) = channel
                    .decode(&bytes)
                    .unwrap_or_else(|r| panic!("{why}: {r:?}"));
                assert_eq!(
                    (frames, used),
                    (vec![incoming(&frame)], bytes.len()),
                    "{why}"
                );
            }
        }
    }
    channel
}

#[test]
fn relay_bounds_are_the_vectors() {
    let v = fixture("runner_relay.json");
    assert_eq!(relay::VERSION, n(&v["version"]));
    assert_eq!(relay::MAX_BODY_BYTES as u64, n(&v["max_body_bytes"]));
    assert_eq!(relay::MAX_PIECE_BYTES as u64, n(&v["max_piece_bytes"]));
    assert_eq!(relay::MAX_FRAME_BYTES as u64, n(&v["max_frame_bytes"]));
    assert_eq!(relay::INITIAL_CREDIT, n(&v["initial_credit"]));
    assert_eq!(host_api::MAX_HEADERS as u64, n(&v["max_headers"]));
    assert_eq!(
        host_api::MAX_HEADER_NAME_BYTES as u64,
        n(&v["max_header_name_bytes"])
    );
    assert_eq!(
        host_api::MAX_HEADER_VALUE_BYTES as u64,
        n(&v["max_header_value_bytes"])
    );
    assert_eq!(
        host_api::MAX_CALL_HEADER_BYTES as u64,
        n(&v["max_signed_header_bytes"])
    );
    assert_eq!(
        host_api::MAX_FRAME_BYTES as u64,
        n(&v["max_attached_frame_bytes"])
    );
    let names = |section: &Value, name: &str| -> Vec<String> {
        cases(section, name)
            .iter()
            .map(|n| s(n).to_owned())
            .collect()
    };
    let ops = names(&v["ops"], "ops");
    assert_eq!(runners().map(Callback::name).collect::<Vec<_>>(), ops);
    assert_eq!(relay::METHODS.to_vec(), names(&v["methods"], "methods"));
    assert_eq!(relay::PURPOSES.to_vec(), names(&v["purposes"], "purposes"));
    assert_eq!(relay::MAX_PATH_BYTES as u64, n(&v["max_path_bytes"]));
    assert_eq!(host_api::MAX_URL_BYTES as u64, n(&v["max_url_bytes"]));
}

#[test]
fn relay_every_frame_the_encoder_refuses_is_not_sent_and_changes_nothing() {
    let v = fixture("runner_relay.json");
    let exchange = cases(&v["exchange"], "exchange");
    for case in cases(&v["encode_refusals"], "encode_refusals") {
        let why = s(&case["why"]);
        let after = n(&case["after"]) as usize;
        let mut channel = play(&v, after);
        // A call no wire names is no `Callback`: the type refuses it.
        if let Some(op) = case["frame"].get("op")
            && named(s(op)).is_none()
        {
            assert_eq!(case.get("member").map(s), Some("op"), "{why}");
            continue;
        }
        let refused = channel.encode(&outgoing(&case["frame"])).err();
        let expected = match (case.get("member"), case.get("reason")) {
            (Some(member), None) => relay::Unsent::Invalid(relay::Invalid(leak(s(member)))),
            (None, Some(_)) => relay::Unsent::Refused(relay_refusal(case)),
            _ => panic!("{why}: a refusal names a member or a reason"),
        };
        assert_eq!(refused, Some(expected), "{why}");
        // The channel numbers the exchange's next runner frame as the
        // vector does: the refused frame took no seq and opened nothing.
        let next = exchange[after..]
            .iter()
            .find(|frame| frame["from"] == "runner")
            .expect(why);
        let frame: Value = serde_json::from_str(&relay_json(next)).expect("JSON");
        let state_free = channel.encode(&outgoing(&frame)).expect(why);
        assert_eq!(*state_free, relay_bytes(next), "{why}");
    }
}

/// A member's name as the crate spells it, `'static`.
fn leak(name: &str) -> &'static str {
    Box::leak(name.to_owned().into_boxed_str())
}

#[test]
fn relay_a_pinned_fetchs_path_and_an_attached_fetchs_url_are_taken_at_their_bounds() {
    let v = fixture("runner_relay.json");
    let exchange = cases(&v["exchange"], "exchange");
    let frame = |index: usize| -> Value {
        serde_json::from_str(&relay_json(&exchange[index])).expect("JSON")
    };
    let mut pinned = frame(2);
    pinned["path"] = format!("/{}", "a".repeat(n(&v["max_path_bytes"]) as usize - 1)).into();
    assert!(play(&v, 2).encode(&outgoing(&pinned)).is_ok());
    let mut attached = frame(8);
    let url = "https://api.example.com/";
    attached["url"] = format!(
        "{url}{}",
        "a".repeat(n(&v["max_url_bytes"]) as usize - url.len())
    )
    .into();
    assert!(play(&v, 8).encode(&outgoing(&attached)).is_ok());
}

#[test]
fn relay_the_runner_plays_its_half_of_the_exchange() {
    let v = fixture("runner_relay.json");
    let count = v["exchange"].as_array().expect("exchange").len();
    let channel = play(&v, count);
    assert!(channel.idle(), "every call answered and every fetch ended");
}

#[test]
fn relay_service_frames_decode_split_anywhere() {
    // The service's frames before the first runner grant, as one stream
    // handed over in two pieces at every split of its first frames.
    let v = fixture("runner_relay.json");
    let exchange = v["exchange"].as_array().expect("exchange");
    let call = play(&v, 1);
    let answer = relay_bytes(&exchange[1]);
    for split in 0..=answer.len() {
        let mut channel = call.clone();
        let (first, used) = channel.decode(&answer[..split]).expect("a prefix waits");
        let rest = [&answer[used..split], &answer[split..]].concat();
        let (second, _used) = channel.decode(&rest).expect("the rest");
        assert_eq!([first, second].concat().len(), 1, "split at {split}");
    }
}

#[test]
fn relay_every_refusal_the_runner_receives_closes_with_its_reason() {
    let v = fixture("runner_relay.json");
    let runner: Vec<&Value> = cases(&v["refusals"], "refusals")
        .iter()
        .filter(|case| case["receiver"] == "runner")
        .collect();
    assert!(
        runner.len() >= 44,
        "{} refusals the runner receives",
        runner.len()
    );
    for case in runner {
        let why = s(&case["why"]);
        let mut channel = play(&v, n(&case["after"]) as usize);
        let refusal = relay_refusal(case);
        assert_eq!(
            channel.decode(&relay_bytes(case)).err(),
            Some(refusal.clone()),
            "{why}"
        );
        let code = if case.get("field").is_some() {
            "malformed"
        } else {
            s(&case["reason"])
        };
        assert_eq!(refusal.close_code(), code, "{why}");
    }
}

// ============================================================================
// worker_auth.json
// ============================================================================

fn call_fields(v: &Value, call: &Value) -> CallFields {
    CallFields {
        attempt: attempt(&v["attempt"]),
        boot: s(&v["boot"]).to_owned(),
        runner: s(&call["runner"]).to_owned(),
        member: s(&v["member"]).to_owned(),
        ts: n(&call["ts"]),
        nonce: s(&call["nonce"]).to_owned(),
    }
}

#[test]
fn auth_a_host_calls_header_is_the_vectors() {
    let v = fixture("worker_auth.json");
    let call = &v["call"];
    let fields = call_fields(&v, call);
    let body = s(&call["body"]).as_bytes();
    // The header's MAC is over the canonical string, which Prima's own tests
    // hold to the vector's.
    let header = fields
        .sign(&key(&v["keys"]["attempt_call_hex"]), body)
        .expect("valid fields");
    assert_eq!(header, s(&call["header"]));
    assert!(header.starts_with("v1 kind=call "));
    assert!(s(&call["canonical"]).starts_with("cyfr-locus/v1/runtime/call\n"));
}

#[test]
fn auth_attempt_keys_sealed_for_a_runner_open_as_their_attempt_and_its_two_keys() {
    let v = fixture("worker_auth.json");
    let sealed = s(&v["sealed_attempt_keys"]["sealed"]);
    let seal_key = key(&v["keys"]["dispatch_seal_hex"]);
    let Ok((named, opened)) = open_attempt_keys(&seal_key, sealed) else {
        panic!("the keys open")
    };
    assert_eq!(named, attempt(&v["attempt"]));
    assert!(opened.call.eq_ct(&key(&v["keys"]["attempt_call_hex"])));
    assert!(opened.seal.eq_ct(&key(&v["keys"]["attempt_seal_hex"])));
    // Under another key, naming another attempt, or with more than two
    // parts, nothing opens.
    let refused = |key: &Key, sealed: &str| open_attempt_keys(key, sealed).is_err();
    assert!(refused(&key(&v["keys"]["attempt_seal_hex"]), sealed));
    let (named, boxed) = sealed.split_once('.').expect("two parts");
    let mut other: Value =
        serde_json::from_slice(&b64::decode_url_carried(named).expect("base64url")).expect("JSON");
    other["fence"] = Value::from(3);
    let renamed = format!("{}.{boxed}", b64::encode_url(other.to_string().as_bytes()));
    assert!(refused(&seal_key, &renamed));
    assert!(refused(&seal_key, &format!("{sealed}.x")));
    let mut extra = other.clone();
    extra["fence"] = Value::from(2);
    extra["more"] = Value::from(1);
    let widened = format!("{}.{boxed}", b64::encode_url(extra.to_string().as_bytes()));
    assert!(refused(&seal_key, &widened));
}

#[test]
fn auth_a_sealed_body_and_answer_reproduce_and_open_only_as_themselves() {
    let v = fixture("worker_auth.json");
    let sealed = &v["sealed_call"];
    let fields = call_fields(&v, &v["call"]);
    let seal = key(&v["keys"]["attempt_seal_hex"]);
    let body = s(&v["call"]["body"]);
    let answer = s(&sealed["answer"]);

    let sealed_body = fields.seal(
        &seal,
        Half::Body,
        body.as_bytes(),
        &iv(&sealed["body_iv_hex"]),
    );
    assert_eq!(sealed_body.expect("sealed"), s(&sealed["body_sealed"]));
    let sealed_answer = fields.seal(
        &seal,
        Half::Answer,
        answer.as_bytes(),
        &iv(&sealed["answer_iv_hex"]),
    );
    assert_eq!(sealed_answer.expect("sealed"), s(&sealed["answer_sealed"]));

    let open = |direction, text: &Value| fields.open(&seal, direction, s(text)).map(|p| p.to_vec());
    assert_eq!(
        open(Half::Body, &sealed["body_sealed"]),
        Ok(body.as_bytes().to_vec())
    );
    assert_eq!(
        open(Half::Answer, &sealed["answer_sealed"]),
        Ok(answer.as_bytes().to_vec())
    );
    // Each opens only as its own direction and call.
    assert_eq!(open(Half::Answer, &sealed["body_sealed"]), Err(Unsealable));
    let other = CallFields {
        nonce: "n_other".to_owned(),
        ..fields.clone()
    };
    assert!(
        other
            .open(&seal, Half::Body, s(&sealed["body_sealed"]))
            .is_err()
    );
}

/// A read assignment as its payload spells it: every member it carries,
/// none for an absent optional one.
fn assignment_json(read: &Assignment) -> Value {
    let mut object = serde_json::json!({
        "v": ASSIGNMENT_VERSION,
        "generation": read.attempt.generation, "service": read.attempt.service, "boot": read.boot,
        "member": read.member, "issued_at": read.issued_at, "claim_by": read.claim_by,
        "execution_id": read.attempt.execution_id, "attempt": read.attempt.attempt,
        "fence": read.attempt.fence, "root_execution_id": read.root_execution_id,
        "athanor_id": read.attempt.athanor_id, "actor": as_json(&read.actor),
        "authority": as_json(&read.authority),
        "input_digest": read.input_digest.to_string(), "timeout_ms": read.timeout_ms, "deadline": read.deadline,
        "lease_until": read.lease_until,
        "reagent": {
            "ref": read.reagent.reference, "digest": read.reagent.digest.to_string(),
            "declared_needs": read.reagent.declared_needs,
        },
    });
    let map = object.as_object_mut().expect("an object");
    if let Some(parent) = &read.parent_execution_id {
        map.insert("parent_execution_id".to_owned(), parent.as_str().into());
    }
    if let Some(step) = &read.step {
        map.insert(
            "step".to_owned(),
            serde_json::json!({ "id": step.id, "generation": step.generation }),
        );
    }
    if let Some(digest) = &read.reagent.activation_digest {
        map["reagent"]
            .as_object_mut()
            .expect("reagent")
            .insert("activation_digest".to_owned(), digest.to_string().into());
    }
    if read.reagent.libraries > 0 {
        map["reagent"]
            .as_object_mut()
            .expect("reagent")
            .insert("libraries".to_owned(), read.reagent.libraries.into());
    }
    object
}

#[test]
fn auth_every_assignment_read_reads_as_its_payload_or_is_refused_with_its_reason() {
    let v = fixture("worker_auth.json");
    let signed = &v["assignment"];
    let read = assignment(s(&signed["token"])).expect("the signed assignment");
    assert_eq!(
        assignment_json(&read),
        serde_json::from_str::<Value>(s(&signed["payload"])).expect("JSON")
    );
    assert_eq!(read.member, s(&v["member"]));

    let reads = &v["assignment_reads"];
    for case in cases(&reads["valid"], "valid") {
        let why = s(&case["why"]);
        let read = assignment(s(&case["token"])).unwrap_or_else(|r| panic!("{why}: {r:?}"));
        assert_eq!(assignment_json(&read), case["payload"], "{why}");
    }
    // The declared needs are taken at their bound, and refused one past it.
    let at_bound = cases(&reads["valid"], "valid").iter().any(|case| {
        case["payload"]["reagent"]["declared_needs"]
            .as_array()
            .map(Vec::len)
            == Some(MAX_NEEDS)
    });
    assert!(at_bound, "no valid assignment holds its needs at MAX_NEEDS");
    // The library count is read at its bound too: a valid case holds it.
    let libraries_at_bound = cases(&reads["valid"], "valid")
        .iter()
        .any(|case| case["payload"]["reagent"]["libraries"].as_u64() == Some(MAX_LIBRARIES));
    assert!(
        libraries_at_bound,
        "no valid assignment holds its libraries at MAX_LIBRARIES"
    );
    let invalid = cases(&reads["invalid"], "invalid");
    assert!(invalid.len() >= 50, "{} invalid assignments", invalid.len());
    for case in invalid {
        let why = s(&case["why"]);
        let reason = match s(&case["reason"]) {
            "malformed" => TokenRefusal::Malformed,
            "unknown_version" => TokenRefusal::UnknownVersion,
            other => panic!("no assignment refusal {other}"),
        };
        assert_eq!(assignment(s(&case["token"])).err(), Some(reason), "{why}");
    }
}

// ============================================================================
// host_api.json
// ============================================================================

// Every URL of host_api.json's urls is one `wire::is_url` takes exactly when
// CYFR does: the case's url is null for one it refuses.
#[test]
fn host_every_url_is_taken_as_prima_takes_it() {
    let v = fixture("host_api.json");
    let urls = cases(&v["urls"], "urls");
    assert!(urls.len() >= 30, "{} urls", urls.len());
    for case in urls {
        let text = s(&case["text"]);
        assert_eq!(wire::is_url(text), !case["url"].is_null(), "{text:?}");
    }
}

// Every case of host_api.json's pinned_urls: the target the runner's frame
// names for a guest's URL, and the origin the pin CYFR answers for it must
// name, from which the service writes the URL it sends and rechecks the
// request with (the case's form, the URL the request's number is bound
// to). The form reads as the same target and origin.
#[test]
fn host_each_pinned_urls_target_and_origin_are_the_vectors() {
    let v = fixture("host_api.json");
    let urls = cases(&v["pinned_urls"], "pinned_urls");
    assert!(urls.len() >= 15, "{} pinned urls", urls.len());
    for case in urls {
        let why = s(&case["why"]);
        let pin = &case["pin"];
        let origin = Origin {
            scheme: s(&pin["scheme"]).to_owned(),
            host: s(&pin["host"])
                .trim_start_matches('[')
                .trim_end_matches(']')
                .to_owned(),
            port: u16::try_from(n(&pin["port"])).expect("a port"),
        };
        for text in [s(&case["url"]), s(&case["form"])] {
            let url = Url::parse(text).unwrap_or_else(|| panic!("{why}: {text}"));
            assert!(url.admissible(), "{why}: {text}");
            assert_eq!(
                url.path_and_query().as_str(),
                s(&case["target"]),
                "{why}: {text}"
            );
            assert_eq!(url.origin().as_ref(), Some(&origin), "{why}: {text}");
        }
    }
}

#[test]
fn host_each_callbacks_class_and_timeout_are_the_vectors() {
    let v = fixture("host_api.json");
    assert_eq!(envelope::VERSION, n(&v["version"]));
    assert_eq!(envelope::MAX_BODY_BYTES as u64, n(&v["max_body_bytes"]));
    for op in runners() {
        let class = match op.retry() {
            Retry::Idempotent => "idempotent",
            Retry::Outcome => "outcome",
            Retry::Keyed => "keyed",
            Retry::Never => "never",
        };
        assert_eq!(class, s(&v["retries"][op.name()]), "{}", op.name());
        assert_eq!(
            host::ANSWER_WITHIN,
            Duration::from_millis(n(&v["timeouts_ms"][op.name()])),
            "{}",
            op.name()
        );
    }
    // The callbacks a runner does not make are the service's alone.
    let theirs: Vec<&String> = v["retries"]
        .as_object()
        .expect("retries")
        .keys()
        .filter(|name| named(name).is_none())
        .collect();
    assert_eq!(theirs, ["attached_fetch", "report_events", "runner_exited"]);
    // What a close may name uncertain: a fetch, then each call the runner
    // can post and never asks again, which is none its relay closes on
    // (take_rate, the service's own).
    let relay = fixture("runner_relay.json");
    let closes: Vec<&str> = relay["codes"]["close"]
        .as_array()
        .expect("the relay's close codes")
        .iter()
        .map(|code| s(&code["code"]))
        .collect();
    let uncertain: Vec<&str> = std::iter::once("fetch")
        .chain(
            runners()
                .filter(|op| op.retry() == Retry::Never && !closes.contains(&op.name()))
                .map(Callback::name),
        )
        .collect();
    assert_eq!(serde_json::json!(uncertain), v["uncertain_ops"]);
}

fn host_fields(fields: &Value) -> CallFields {
    CallFields {
        attempt: attempt(fields),
        boot: s(&fields["boot"]).to_owned(),
        runner: s(&fields["runner"]).to_owned(),
        member: s(&fields["member"]).to_owned(),
        ts: n(&fields["ts"]),
        nonce: s(&fields["nonce"]).to_owned(),
    }
}

/// `op`'s reading of the opened answer `plain`.
fn answered(op: Callback, plain: &[u8]) -> Result<Reading, cyfr_runner::host::Unanswered> {
    cyfr_runner::host::answered(op, zeroize::Zeroizing::new(plain.to_vec()))
}

/// A reading as the vectors write one: a large answer's value read from
/// its text.
fn reading_json(reading: &Reading) -> Value {
    match reading {
        Reading::Ok(value) => serde_json::json!({ "ok": value.value() }),
        Reading::Admitted { answer, .. } => serde_json::json!({ "ok": answer.value() }),
        Reading::Disclosed(value) => serde_json::json!({ "ok": value.as_str() }),
        Reading::Raw { text, at } => {
            let value: Value = serde_json::from_slice(&text[at.clone()]).expect("its value");
            serde_json::json!({ "ok": value })
        }
        Reading::Refused(name) => serde_json::json!({ "refused": name }),
        Reading::Line { refusal, ask_no } => {
            serde_json::json!({ "line": { "refusal": refusal, "ask_no": ask_no } })
        }
        Reading::GuestError {
            kind,
            message,
            remediation,
        } => {
            let mut error =
                serde_json::json!({ "type": kind.as_str(), "message": message.as_str() });
            if let Some(remediation) = remediation {
                error["remediation"] = remediation.value().clone();
            }
            serde_json::json!({ "guest_error": error })
        }
        Reading::Failed(message) => serde_json::json!({ "failed": message.as_str() }),
        Reading::Unanswered => panic!("no answer to a call reads so"),
    }
}

/// An answer's wire form, as the reading of it says it: what a whole
/// refusal carries, and nothing else.
fn answer_of(reading: &Value) -> Value {
    let (kind, value) = reading
        .as_object()
        .and_then(|o| o.iter().next())
        .expect("a reading");
    let mut answer = serde_json::json!({ "v": envelope::VERSION });
    match kind.as_str() {
        "ok" => answer["ok"] = value.clone(),
        "refused" => answer["error"] = value.clone(),
        "line" => {
            answer["error"] = value["refusal"].clone();
            answer["ask_no"] = value["ask_no"].clone();
        }
        "guest_error" => {
            answer["error"] = "guest_error".into();
            for (member, field) in value.as_object().expect("an error") {
                answer[member.as_str()] = field.clone();
            }
        }
        "failed" => {
            answer["error"] = "failed".into();
            answer["message"] = value.clone();
        }
        other => panic!("no reading {other}"),
    }
    answer
}

#[test]
fn host_every_call_a_runner_makes_crosses_as_the_vectors_write_it() {
    let v = fixture("host_api.json");
    let call_key = key(&v["keys"]["attempt_call_hex"]);
    let seal_key = key(&v["keys"]["attempt_seal_hex"]);
    let mut made = Vec::new();
    for case in cases(&v["calls"], "calls") {
        let callback = s(&case["callback"]);
        let Some(op) = named(callback) else {
            // Only the service makes attached_fetch: its answer is frames.
            assert_eq!(callback, "attached_fetch");
            continue;
        };
        made.push(callback);
        let fields = host_fields(&case["fields"]);
        let body = s(&case["body"]);
        let parsed: Value = serde_json::from_str(body).expect("JSON");
        let written = wire::request_body(op.name(), parsed["args"].as_object().expect("args"));
        assert_eq!(written.as_str(), body, "{callback}");

        let sealed = fields.seal(
            &seal_key,
            Half::Body,
            body.as_bytes(),
            &iv(&case["body_iv_hex"]),
        );
        assert_eq!(
            sealed.expect("sealed"),
            s(&case["body_sealed"]),
            "{callback}"
        );
        let header = fields.sign(&call_key, s(&case["body_sealed"]).as_bytes());
        assert_eq!(header.expect("signed"), s(&case["header"]), "{callback}");

        let opened = fields.open(&seal_key, Half::Answer, s(&case["answer_sealed"]));
        let opened = opened.expect("opened");
        assert_eq!(&opened[..], s(&case["answer"]).as_bytes(), "{callback}");
        let answer: Value = serde_json::from_str(s(&case["answer"])).expect("JSON");
        let reading = answered(op, &opened).unwrap_or_else(|why| panic!("{callback}: {why:?}"));
        assert_eq!(
            reading_json(&reading),
            serde_json::json!({ "ok": answer["ok"] }),
            "{callback}"
        );
        discloses(&v, callback, &fields, case);
        if let Some(admits) = case.get("admits") {
            let opened = fields.open(&seal_key, Half::Admits, s(&case["admits_sealed"]));
            assert_eq!(&opened.expect("opened")[..], s(admits).as_bytes());
            let opened = fields.open(&seal_key, Half::Answer, s(&case["admits_sealed"]));
            assert_eq!(opened, Err(Unsealable));
        }

        // Each refusal reads as exactly what it carries; another version's
        // is no answer at all.
        for refusal in cases(&case["refusals"], "refusals") {
            let text = s(&refusal["answer"]);
            let refused: Value = serde_json::from_str(text).expect("JSON");
            match answered(op, text.as_bytes()) {
                Ok(reading) => assert_eq!(
                    answer_of(&reading_json(&reading)),
                    refused,
                    "{callback}: {text}"
                ),
                Err(host::Unanswered::OtherVersion) => {
                    assert_eq!(refused["error"], "unknown_version")
                }
                Err(host::Unanswered::Lost) => panic!("{callback}: {text} read as no answer"),
                Err(host::Unanswered::TooDeep) => panic!("{callback}: {text} read as too deep"),
            }
        }
    }
    let all: Vec<&str> = runners().map(Callback::name).collect();
    assert_eq!(made, all, "every callback a runner makes has its call");
}

#[test]
fn host_every_outcome_a_runner_closes_with_is_the_vectors() {
    use cyfr_runner::attempt::End;
    use prima::locus::host_api::BoundaryRefusal;

    let v = fixture("host_api.json");
    let mut ends = Vec::new();
    for case in cases(&v["outcome_cases"], "outcome_cases") {
        let outcome = &case["outcome"];
        let said = || outcome["error"].as_str().unwrap_or("boom").to_owned();
        // One CYFR refuses is none a runner writes, however its run ended
        // and whatever is uncertain of it. Its fence is its assignment's,
        // which refuses one that is not positive.
        let Some(end) = case["end"].as_str() else {
            if outcome["fence"] == 0 {
                continue;
            }
            for end in [
                End::Completed(document(&outcome["output"])),
                End::Failed(said()),
                End::Refused(BoundaryRefusal::InvalidArguments),
                End::Abandoned(said()),
            ] {
                let op = end.op();
                let written = end.outcome(
                    s(&outcome["attempt"]),
                    s(&outcome["execution_id"]),
                    outcome["fence"].as_u64().expect("a fence"),
                    outcome.get("uncertain").unwrap_or(&Value::Array(vec![])),
                );
                assert!(
                    op.name() != s(&case["callback"]) || as_written(&written) != *outcome,
                    "a runner writes what CYFR refuses: {}",
                    case["why"]
                );
            }
            continue;
        };
        let closing = match end {
            "completed" => End::Completed(document(&outcome["output"])),
            "failed" => End::Failed(said()),
            "refused" => End::Refused(BoundaryRefusal::from_name(s(&outcome["reason"])).unwrap()),
            "abandoned" => End::Abandoned(said()),
            other => panic!("no end {other}"),
        };
        assert_eq!(closing.op().name(), s(&case["callback"]), "{end}");
        let written = closing.outcome(
            s(&outcome["attempt"]),
            s(&outcome["execution_id"]),
            outcome["fence"].as_u64().expect("a fence"),
            &outcome["uncertain"],
        );
        assert_eq!(&as_written(&written), outcome, "{end}");
        ends.push(end);
    }
    assert_eq!(ends, ["completed", "failed", "refused", "abandoned"]);

    // A call that left a post uncertain was no call refused unrun: it
    // closes failed, the post with it.
    let post = serde_json::json!([{"op": "storage", "key": "n_storage"}]);
    let closed = as_written(
        &End::Refused(BoundaryRefusal::InvalidArguments).outcome("att", "exec", 2, &post),
    );
    assert_eq!(closed["status"], "failed");
    assert_eq!(closed["uncertain"], post);
}

// A child's connection crosses as an optional member of its admit_child
// args: each case's body is the one the runner writes, sealed and signed
// as the vector does, and its answer reads as what it carries, the child
// admitted or CYFR's refusal of the connection.
#[test]
fn host_every_connection_case_crosses_as_the_vectors_write_it() {
    let v = fixture("host_api.json");
    let call_key = key(&v["keys"]["attempt_call_hex"]);
    let seal_key = key(&v["keys"]["attempt_seal_hex"]);
    let mut names = Vec::new();
    for case in cases(&v["connection_cases"], "connection_cases") {
        let name = s(&case["name"]);
        names.push(name);
        let op = named(s(&case["callback"])).expect("a runner's callback");
        let fields = host_fields(&case["fields"]);
        let body = s(&case["body"]);
        let parsed: Value = serde_json::from_str(body).expect("JSON");
        let written = wire::request_body(op.name(), parsed["args"].as_object().expect("args"));
        assert_eq!(written.as_str(), body, "{name}");
        let sealed = fields.seal(
            &seal_key,
            Half::Body,
            body.as_bytes(),
            &iv(&case["body_iv_hex"]),
        );
        assert_eq!(sealed.expect("sealed"), s(&case["body_sealed"]), "{name}");
        let header = fields.sign(&call_key, s(&case["body_sealed"]).as_bytes());
        assert_eq!(header.expect("signed"), s(&case["header"]), "{name}");
        let opened = fields
            .open(&seal_key, Half::Answer, s(&case["answer_sealed"]))
            .expect("opened");
        assert_eq!(&opened[..], s(&case["answer"]).as_bytes(), "{name}");
        let answer: Value = serde_json::from_str(s(&case["answer"])).expect("JSON");
        let reading = answered(op, &opened).unwrap_or_else(|why| panic!("{name}: {why:?}"));
        assert_eq!(answer_of(&reading_json(&reading)), answer, "{name}");
    }
    assert_eq!(names, ["omitted", "named", "entry"]);
}

// A question's calls, in the order one attempt asks: each body the one the
// runner writes, sealed and signed as the vector does, and each answer
// read as the value it carries. What the question import makes of each
// answer is imports.rs's `the_question_cases_are_answered_to_the_guest_as_the_vector_says`.
#[test]
fn host_every_question_case_crosses_as_the_vectors_write_it() {
    let v = fixture("host_api.json");
    let call_key = key(&v["keys"]["attempt_call_hex"]);
    let seal_key = key(&v["keys"]["attempt_seal_hex"]);
    let mut names = Vec::new();
    for case in cases(&v["question_cases"]["cases"], "question_cases") {
        let name = s(&case["name"]);
        names.push(name);
        let op = named(s(&case["callback"])).expect("a runner's callback");
        let fields = host_fields(&case["fields"]);
        let body = s(&case["body"]);
        let parsed: Value = serde_json::from_str(body).expect("JSON");
        let written = wire::request_body(op.name(), parsed["args"].as_object().expect("args"));
        assert_eq!(written.as_str(), body, "{name}");
        let sealed = fields.seal(
            &seal_key,
            Half::Body,
            body.as_bytes(),
            &iv(&case["body_iv_hex"]),
        );
        assert_eq!(sealed.expect("sealed"), s(&case["body_sealed"]), "{name}");
        let header = fields.sign(&call_key, s(&case["body_sealed"]).as_bytes());
        assert_eq!(header.expect("signed"), s(&case["header"]), "{name}");
        let opened = fields
            .open(&seal_key, Half::Answer, s(&case["answer_sealed"]))
            .expect("opened");
        assert_eq!(&opened[..], s(&case["answer"]).as_bytes(), "{name}");
        let answer: Value = serde_json::from_str(s(&case["answer"])).expect("JSON");
        let reading = answered(op, &opened).unwrap_or_else(|why| panic!("{name}: {why:?}"));
        assert_eq!(answer_of(&reading_json(&reading)), answer, "{name}");
    }
    assert_eq!(
        names,
        [
            "opened",
            "keyed_replay",
            "changed",
            "paced",
            "paced_admitted",
            "unwatched",
            "invalid",
            "wait_timed_out",
            "allowed",
            "denied",
            "unavailable"
        ]
    );
}

// A guarded call's number, through each of its decisions in the order one
// attempt makes them: every call the runner makes is the body it writes,
// each answer read as what it carries, a refusal by the number naming it
// (each case is sealed under its own attempt's keys, derived from the root
// key no runner holds: the calls' cases hold the sealing); every decision
// of one call,
// its question's wait and its repeat among them, names the call's one
// number. An attached fetch is the service's call: its refusal by the
// number reads as one naming its call id, and its repeat keeps the number
// and every stable member under a fresh call id. What the imports make of
// each answer is imports.rs's guarded tests.
#[test]
fn host_every_guarded_case_crosses_as_the_vectors_write_it() {
    let v = fixture("host_api.json");
    let sections = v["guarded_cases"].as_object().expect("the guarded cases");
    let names: BTreeSet<&str> = sections.keys().map(String::as_str).collect();
    assert_eq!(
        names,
        BTreeSet::from(["attached", "pin", "pin_denied", "secret", "storage"])
    );
    for (section, calls) in sections {
        let mut numbers = BTreeSet::new();
        let mut attached: Vec<Value> = Vec::new();
        for case in cases(calls, section) {
            let name = format!("{section} {}", s(&case["name"]));
            let callback = s(&case["callback"]);
            let body = s(&case["body"]);
            let parsed: Value = serde_json::from_str(body).expect("JSON");
            let args = parsed["args"].as_object().expect("args");
            numbers.insert(n(&args["ask_no"]));
            let Some(op) = named(callback) else {
                assert_eq!(callback, "attached_fetch", "{name}");
                if let Some(answer) = case["answer"].as_str() {
                    let read = answered(Callback::AttachedFetch, answer.as_bytes())
                        .unwrap_or_else(|why| panic!("{name}: {why:?}"));
                    let refused: Value = serde_json::from_str(answer).expect("JSON");
                    assert_eq!(refused["call_id"], args["call_id"], "{name}");
                    let mut read = answer_of(&reading_json(&read));
                    read["call_id"] = refused["call_id"].clone();
                    assert_eq!(read, refused, "{name}");
                }
                attached.push(Value::Object(args.clone()));
                continue;
            };
            let written = wire::request_body(op.name(), args);
            assert_eq!(written.as_str(), body, "{name}");
            let text = s(&case["answer"]);
            let answer: Value = serde_json::from_str(text).expect("JSON");
            let reading =
                answered(op, text.as_bytes()).unwrap_or_else(|why| panic!("{name}: {why:?}"));
            assert_eq!(answer_of(&reading_json(&reading)), answer, "{name}");
            discloses(&v, &name, &host_fields(&case["fields"]), case);
        }
        // A secret's get is a call of its own each time; any other
        // section's decisions are one call's.
        if section == "secret" {
            assert_eq!(numbers.len(), cases(calls, section).len(), "{section}");
        } else {
            assert_eq!(numbers.len(), 1, "{section}: {numbers:?}");
        }
        if let [first, repeat] = attached.as_slice() {
            let stable = |args: &Value| {
                let mut args = args.clone();
                args.as_object_mut().expect("args").remove("call_id");
                args
            };
            assert_eq!(stable(first), stable(repeat), "{section}");
            assert_ne!(first["call_id"], repeat["call_id"], "{section}");
        } else {
            assert!(attached.is_empty(), "{section}: {attached:?}");
        }
    }
}

// The refusals a pin's answer may be are Prima's, a guarded call's by its
// number among them.
#[test]
fn host_a_pins_refusals_are_the_vectors() {
    let v = fixture("host_api.json");
    let names: Vec<&str> = cases(&v["pin_refusal_names"], "pin_refusal_names")
        .iter()
        .map(s)
        .collect();
    assert_eq!(host::PIN_REFUSALS.to_vec(), names);
    assert!(
        host::LINE_REFUSALS
            .iter()
            .all(|line| host::PIN_REFUSALS.contains(line))
    );
}

/// A host reached through a scripted relay: each try meets the next answer
/// of the case, its answer sealed to the try's own header.
struct Scripted {
    answers: Vec<Value>,
    keyed: Keyed,
    iv: [u8; 12],
    posted: Vec<(String, Vec<u8>)>,
}

impl Scripted {
    fn new(v: &Value, caller: &Caller, answers: Vec<Value>) -> Self {
        let iv = iv(&v["calls"][0]["answer_iv_hex"]);
        Scripted {
            answers,
            keyed: caller.keyed.clone(),
            iv,
            posted: Vec::new(),
        }
    }
}

/// The call fields a header names.
fn header_fields(header: &str) -> CallFields {
    let pairs: BTreeMap<&str, &str> = header
        .split(' ')
        .skip(1)
        .map(|token| token.split_once('=').expect("name=value"))
        .collect();
    CallFields {
        attempt: Attempt {
            athanor_id: pairs["athanor_id"].to_owned(),
            execution_id: pairs["execution_id"].to_owned(),
            attempt: pairs["attempt"].to_owned(),
            fence: pairs["fence"].parse().expect("fence"),
            generation: pairs["generation"].parse().expect("generation"),
            service: pairs["service"].to_owned(),
        },
        boot: pairs["boot"].to_owned(),
        runner: pairs["runner"].to_owned(),
        member: pairs["member"].to_owned(),
        ts: pairs["ts"].parse().expect("ts"),
        nonce: pairs["nonce"].to_owned(),
    }
}

impl Post for Scripted {
    async fn place(&mut self, _op: Callback) -> Option<Place> {
        Some(Place::default())
    }

    async fn post(
        &mut self,
        _op: Callback,
        header: String,
        body: Vec<u8>,
        _place: Place,
    ) -> Option<Reached> {
        // A try past the case's answers meets none: the case's count of
        // posts then names the extra one.
        let answer = self.answers.get(self.posted.len()).cloned();
        let fields = header_fields(&header);
        self.posted.push((header, body));
        let answer = answer?;
        let status = status(&answer["status"])?;
        let body = match (answer.get("answer"), answer.get("plain")) {
            (Some(json), _) => fields
                .seal(
                    &self.keyed.keys.seal,
                    Half::Answer,
                    s(json).as_bytes(),
                    &self.iv,
                )
                .expect("sealed")
                .into_bytes(),
            (None, Some(plain)) => s(plain).as_bytes().to_vec(),
            (None, None) => panic!("an answer with neither a sealed answer nor a plain body"),
        };
        Some(Reached { status, body })
    }
}

fn caller(v: &Value) -> Caller {
    let fields = &v["calls"][0]["fields"];
    Caller {
        keyed: Keyed {
            attempt: attempt(fields),
            keys: Arc::new(AttemptKeys {
                call: key(&v["keys"]["attempt_call_hex"]),
                seal: key(&v["keys"]["attempt_seal_hex"]),
            }),
        },
        boot: s(&fields["boot"]).to_owned(),
        runner: s(&fields["runner"]).to_owned(),
        member: s(&fields["member"]).to_owned(),
        recipient: recipient_of(v, s(&fields["attempt"])),
    }
}

/// The key pair of `attempt`, as the vectors write one.
fn recipient_of(v: &Value, attempt: &str) -> Recipient {
    let case = cases(&v["recipients"], "recipients")
        .iter()
        .find(|case| s(&case["attempt"]) == attempt)
        .unwrap_or_else(|| panic!("no recipient of {attempt}"));
    let recipient = Recipient::of(&hex_bytes(s(&case["private_key_hex"]))).expect("a private key");
    assert_eq!(recipient.public_key(), s(&case["public_key"]), "{attempt}");
    recipient
}

/// Holds that a call that discloses something names the recipient the vectors
/// give its attempt, and that what it is answered opens as that answer alone.
fn discloses(v: &Value, name: &str, fields: &CallFields, case: &Value) {
    let op = named(s(&case["callback"])).expect("a runner's callback");
    let answer: Value = serde_json::from_str(s(&case["answer"])).expect("JSON");
    let body: Value = serde_json::from_str(s(&case["body"])).expect("JSON");
    if !host::discloses(op) {
        assert!(body["args"].get("recipient").is_none(), "{name}");
        return;
    }
    let attempt = &fields.attempt.attempt;
    let recipient = recipient_of(v, attempt);
    assert_eq!(
        body["args"]["recipient"]["public_key"],
        recipient.public_key(),
        "{name}"
    );
    let Some(sealed) = answer.get("ok") else {
        return;
    };
    assert_eq!(
        prima::locus::recipient::runner_context(fields).as_deref(),
        Ok(s(&case["disclosed"]["context"])),
        "{name}"
    );
    let open = |recipient: &Recipient, fields: &CallFields| {
        recipient
            .open(fields, s(&sealed["enc"]), s(&sealed["ciphertext"]))
            .map(|value| String::from_utf8(value.to_vec()).expect("text"))
    };
    assert_eq!(
        open(&recipient, fields).as_deref(),
        Ok(s(&case["disclosed"]["plaintext"])),
        "{name}"
    );
    assert_eq!(open(&Recipient::default(), fields), Err(Unopened), "{name}");
    let others: [fn(&mut CallFields); 11] = [
        |f| f.attempt.athanor_id.push('x'),
        |f| f.attempt.execution_id.push('x'),
        |f| f.attempt.attempt.push('x'),
        |f| f.attempt.fence += 1,
        |f| f.attempt.generation += 1,
        |f| f.attempt.service.push('x'),
        |f| f.boot.push('x'),
        |f| f.runner.push('x'),
        |f| f.member.push('x'),
        |f| f.ts += 1,
        |f| f.nonce.push('x'),
    ];
    for (field, change) in others.iter().enumerate() {
        let mut other = fields.clone();
        change(&mut other);
        assert_eq!(open(&recipient, &other), Err(Unopened), "{name}: {field}");
    }
}

#[tokio::test]
async fn host_every_answer_outcome_is_the_calls() {
    let v = fixture("host_api.json");
    let caller = caller(&v);
    let outcomes = cases(&v["answer_outcomes"], "answer_outcomes");
    assert!(outcomes.len() >= 45, "{} answer outcomes", outcomes.len());
    for case in outcomes {
        let why = s(&case["why"]);
        let op = named(s(&case["callback"])).expect("a runner's callback");
        let mut post = Scripted::new(&v, &caller, cases(&case["answers"], "answers").clone());
        let outcome = host::call(
            &mut post,
            &caller,
            op,
            &wire::request_body(op.name(), &Map::new()),
        )
        .await;
        // The outcome, and an answer's reading, as the vectors write them.
        let (name, reading) = match &outcome {
            Outcome::Answered(reading) => ("answer", reading_json(reading)),
            Outcome::Lost => ("lost", Value::Null),
            Outcome::Uncertain => ("uncertain", Value::Null),
            Outcome::TooLarge => ("too_large", Value::Null),
            Outcome::TooDeep => ("too_deep", Value::Null),
            Outcome::Stopped => unreachable!("a scripted post is never stopped"),
        };
        // A value nested past what this file's reader takes is its JSON
        // text, read as the crate reads it.
        let expected = match case.get("reading") {
            Some(reading) if reading.get("ok_json").is_some() => {
                let mut reader = serde_json::Deserializer::from_str(s(&reading["ok_json"]));
                reader.disable_recursion_limit();
                let ok: Value = serde::Deserialize::deserialize(&mut reader).expect("JSON");
                serde_json::json!({ "ok": ok })
            }
            reading => reading.cloned().unwrap_or(Value::Null),
        };
        assert_eq!((name, reading), (s(&case["outcome"]), expected), "{why}");
        assert_eq!(post.posted.len() as u64, n(&case["posted"]), "{why}");

        // A try asked again is the same body under a fresh header.
        if let [(first_header, first), (second_header, second)] = post.posted.as_slice() {
            assert_ne!(first_header, second_header, "{why}");
            let open = |header: &str, body: &[u8]| {
                let sealed = std::str::from_utf8(body).expect("base64url");
                header_fields(header)
                    .open(&caller.keyed.keys.seal, Half::Body, sealed)
                    .expect("opens")
                    .to_vec()
            };
            assert_eq!(
                open(first_header, first),
                open(second_header, second),
                "{why}"
            );
        }
    }
}

/// A relay whose answers never come.
struct Silent(usize);

impl Post for Silent {
    async fn place(&mut self, _op: Callback) -> Option<Place> {
        Some(Place::default())
    }

    async fn post(
        &mut self,
        _op: Callback,
        _header: String,
        _body: Vec<u8>,
        _place: Place,
    ) -> Option<Reached> {
        self.0 += 1;
        std::future::pending().await
    }
}

#[tokio::test(start_paused = true)]
async fn host_an_answer_later_than_the_callbacks_timeout_is_lost() {
    let v = fixture("host_api.json");
    let caller = caller(&v);
    for (name, outcome, tries) in [
        ("renew", Outcome::Lost, 2),
        ("take_rate", Outcome::Uncertain, 1),
    ] {
        let op = named(name).expect("a callback");
        let timeout = Duration::from_millis(n(&v["timeouts_ms"][name]));
        let mut post = Silent(0);
        let started = tokio::time::Instant::now();
        assert_eq!(
            host::call(
                &mut post,
                &caller,
                op,
                &wire::request_body(op.name(), &Map::new())
            )
            .await,
            outcome,
            "{name}"
        );
        assert_eq!(
            (post.0, started.elapsed()),
            (tries, timeout * tries as u32),
            "{name}"
        );
    }
}

#[tokio::test]
async fn host_a_body_past_the_hosts_bound_is_too_large_and_never_posted() {
    let v = fixture("host_api.json");
    let caller = caller(&v);
    let bound = n(&v["max_body_bytes"]) as usize;
    let mut args = Map::new();
    args.insert("deltas".to_owned(), "x".repeat(bound).into());
    let mut post = Scripted::new(&v, &caller, Vec::new());
    let op = Callback::PushDeltas;
    assert_eq!(
        host::call(
            &mut post,
            &caller,
            op,
            &wire::request_body(op.name(), &args)
        )
        .await,
        Outcome::TooLarge
    );
    assert!(post.posted.is_empty());
}

// ============================================================================
// What a runner holds
// ============================================================================

/// A marker for a secret, which no public `Debug` or error may print.
const MARKER: &str = "MARKERq7v2";

fn no_marker(why: &str, printed: String) {
    assert!(
        !printed.contains(MARKER),
        "{why} prints the secret: {printed}"
    );
}

#[test]
fn holding_no_debug_or_error_form_prints_a_token_an_input_a_key_or_a_disclosed_field() {
    let control_v = fixture("runner_control.json");
    let assign = &cases(&control_v["valid"], "valid")[0];
    let line = s(&assign["line"]);
    let key_hex = s(&assign["message"]["keys"]["call"]);
    let marked = line
        .replacen(
            "\"assignment\":\"",
            &format!("\"assignment\":\"{MARKER}"),
            1,
        )
        .replacen(
            "\"input\":\"eyJxdWVyeSI6InNlbGVjdCAxIn0=\"",
            &format!("\"input\":\"{}\"", b64::encode(MARKER.as_bytes())),
            1,
        );
    assert!(
        marked.contains(&b64::encode(MARKER.as_bytes())),
        "the input carries the marker"
    );
    // An assign, decoded: its token, its input and its keys.
    let message = control::decode(marked.as_bytes()).expect("the marked assign");
    no_marker("an assign", format!("{message:?}"));
    assert!(
        !format!("{message:?}").contains(key_hex),
        "an assign prints its key"
    );
    // An assign refused: the reason names a member, never a value.
    let refused = control::decode(marked.replacen("\"keys\":", "\"keyz\":", 1).as_bytes());
    no_marker("a refused assign", format!("{refused:?}"));

    // A disclosed field in each reading of an answer.
    let op = Callback::OauthToken;
    for answer in [
        format!(r#"{{"v":5,"ok":{{"access_token":"{MARKER}"}}}}"#),
        format!(
            r#"{{"v":5,"error":"guest_error","type":"{MARKER}","message":"{MARKER}","remediation":{{"m":"{MARKER}"}}}}"#
        ),
        format!(r#"{{"v":5,"error":"failed","message":"{MARKER}"}}"#),
    ] {
        let reading = answered(op, answer.as_bytes()).expect("an answer");
        no_marker(&answer, format!("{:?}", Outcome::Answered(reading)));
    }
    no_marker(
        "a parsed value",
        format!("{:?}", wire::parse(format!("\"{MARKER}\"").as_bytes())),
    );
    // An answer read before its refusal is checked: its name and fields.
    for answer in [
        format!(r#"{{"v":5,"error":"{MARKER}"}}"#),
        format!(r#"{{"v":5,"error":"lost","detail":"{MARKER}"}}"#),
        format!(r#"{{"v":5,"ok":"{MARKER}"}}"#),
    ] {
        let read = wire::parse(answer.as_bytes()).and_then(wire::read_answer);
        assert!(read.is_some(), "{answer} reads as an answer");
        no_marker(&answer, format!("{read:?}"));
    }

    // An assignment read: its authority and actor.
    let auth_v = fixture("worker_auth.json");
    let mut payload: Value =
        serde_json::from_str(s(&auth_v["assignment"]["payload"])).expect("JSON");
    payload["authority"]["marker"] = MARKER.into();
    payload["actor"]["request_id"] = MARKER.into();
    let mac = b64::encode_url(&unhex(&auth_v["keys"]["assign_hex"]));
    let token = format!("{}.{mac}", b64::encode_url(payload.to_string().as_bytes()));
    let read = assignment(&token).expect("the marked assignment");
    assert_eq!(
        read.authority.get("marker"),
        Some(&MARKER.into()),
        "the read holds the field it hides"
    );
    no_marker("an assignment", format!("{read:?}"));
}

#[test]
fn wire_a_member_named_as_the_parser_names_a_number_is_a_member_and_an_integer_is_kept() {
    // The parser hands the reader a number under this name: a member
    // really named so is a member, as Prima reads it.
    let private = "$serde_json::private::Number";
    for (document, at) in [
        (format!(r#"{{"{private}":"5"}}"#), format!("/{private}")),
        (
            format!(r#"{{"v":5,"ok":{{"{private}":"18446744073709551617"}}}}"#),
            format!("/ok/{private}"),
        ),
        (
            format!(r#"[{{"a":1,"{private}":"5"}}]"#),
            format!("/0/{private}"),
        ),
        // Escaped, the name is the same name.
        (
            r#"{"\u0024serde_json::private::Number":"5"}"#.to_owned(),
            format!("/{private}"),
        ),
    ] {
        let read =
            wire::parse(document.as_bytes()).unwrap_or_else(|| panic!("{document} is not read"));
        assert!(
            read.value().pointer(&at).is_some_and(Value::is_string),
            "{document}"
        );
    }
    // CYFR's answer carrying one is its answer, not a lost one.
    let answer = format!(r#"{{"v":5,"ok":{{"{private}":"1"}}}}"#);
    let op = Callback::ToolCall;
    assert!(matches!(
        answered(op, answer.as_bytes()),
        Ok(Reading::Raw { .. })
    ));
    let whole =
        wire::parse(br#"{"n":18446744073709551617,"m":-18446744073709551617}"#).expect("JSON");
    assert_eq!(whole.value()["n"].to_string(), "18446744073709551617");
    assert_eq!(whole.value()["m"].to_string(), "-18446744073709551617");
}

/// Whether `read`, the crate's reading of a document, is the value
/// `expected` Prima reads it as: an integer by its digits, minus zero the
/// integer zero; a float as the double its text names, which is what a
/// reader of the text the crate hands on reads (Jason reads an underflow
/// as 0.0 and drops the sign of a zero with an exponent and no fraction,
/// which `==` on doubles does not tell apart).
fn reads_as(read: &Value, expected: &Value) -> bool {
    match (read, expected) {
        (Value::Number(read), Value::Number(expected)) => {
            let (read, expected) = (read.to_string(), expected.to_string());
            let float = |text: &str| text.contains(['.', 'e', 'E']);
            match (float(&read), float(&expected)) {
                (false, false) => {
                    let whole = |text: &str| match text {
                        "-0" => "0".to_owned(),
                        text => text.to_owned(),
                    };
                    whole(&read) == whole(&expected)
                }
                (true, true) => read.parse::<f64>().ok() == expected.parse::<f64>().ok(),
                _ => false,
            }
        }
        (Value::Array(read), Value::Array(expected)) => {
            read.len() == expected.len() && read.iter().zip(expected).all(|(a, b)| reads_as(a, b))
        }
        (Value::Object(read), Value::Object(expected)) => {
            read.len() == expected.len()
                && read
                    .iter()
                    .all(|(name, a)| expected.get(name).is_some_and(|b| reads_as(a, b)))
        }
        (read, expected) => read == expected,
    }
}

/// The vector file's value as it is written. serde_json's own `Value`
/// reads an object whose first member is named
/// `$serde_json::private::Number`, the name its parser hands a number to a
/// reader under, as that number; this reads every member's name as bytes,
/// as the parser spells a real one, so such a member is a member.
struct Written(Value);

impl<'de> serde::Deserialize<'de> for Written {
    fn deserialize<D: serde::Deserializer<'de>>(reader: D) -> Result<Written, D::Error> {
        reader.deserialize_any(WrittenVisitor)
    }
}

struct WrittenVisitor;

impl<'de> serde::de::Visitor<'de> for WrittenVisitor {
    type Value = Written;

    fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("a JSON value")
    }

    fn visit_bool<E>(self, value: bool) -> Result<Written, E> {
        Ok(Written(Value::Bool(value)))
    }

    fn visit_i64<E>(self, value: i64) -> Result<Written, E> {
        Ok(Written(Value::from(value)))
    }

    fn visit_u64<E>(self, value: u64) -> Result<Written, E> {
        Ok(Written(Value::from(value)))
    }

    fn visit_str<E>(self, value: &str) -> Result<Written, E> {
        Ok(Written(Value::String(value.to_owned())))
    }

    fn visit_unit<E>(self) -> Result<Written, E> {
        Ok(Written(Value::Null))
    }

    fn visit_seq<A: serde::de::SeqAccess<'de>>(self, mut items: A) -> Result<Written, A::Error> {
        let mut list = Vec::new();
        while let Some(Written(item)) = items.next_element()? {
            list.push(item);
        }
        Ok(Written(Value::Array(list)))
    }

    fn visit_map<A: serde::de::MapAccess<'de>>(self, mut members: A) -> Result<Written, A::Error> {
        use serde::de::Error as _;
        let mut object = Map::new();
        while let Some(Name(name)) = members.next_key()? {
            let Some(name) = name else {
                let text: String = members.next_value()?;
                return text
                    .parse()
                    .map(|number| Written(Value::Number(number)))
                    .map_err(A::Error::custom);
            };
            let Written(member) = members.next_value()?;
            object.insert(name, member);
        }
        Ok(Written(Value::Object(object)))
    }
}

/// A member's name, or none for the name the parser hands a number under,
/// which reaches `visit_str` where a real name reaches `visit_bytes`.
struct Name(Option<String>);

impl<'de> serde::Deserialize<'de> for Name {
    fn deserialize<D: serde::Deserializer<'de>>(reader: D) -> Result<Name, D::Error> {
        reader.deserialize_bytes(NameVisitor)
    }
}

struct NameVisitor;

impl<'de> serde::de::Visitor<'de> for NameVisitor {
    type Value = Name;

    fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("a member's name")
    }

    fn visit_str<E>(self, _number: &str) -> Result<Name, E> {
        Ok(Name(None))
    }

    fn visit_bytes<E: serde::de::Error>(self, name: &[u8]) -> Result<Name, E> {
        String::from_utf8(name.to_vec())
            .map(|name| Name(Some(name)))
            .map_err(E::custom)
    }
}

#[test]
fn wire_every_document_reads_as_prima_reads_it_and_every_one_it_refuses_is_refused() {
    // The one reader of every JSON document the runner takes, a guest's
    // bound for CYFR among them (its output, a child's call, a
    // storage or HTTP request), held to the documents Prima's reader is.
    let v = {
        use serde::Deserialize as _;
        let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("../../../contracts/vectors/wire_json.json");
        let text = std::fs::read(&path).expect("the vector file");
        let mut reader = serde_json::Deserializer::from_slice(&text);
        reader.disable_recursion_limit();
        Written::deserialize(&mut reader).expect("the vectors").0
    };
    let longest = n(&v["max_integer_chars"]) as usize;
    assert_eq!(MAX_INTEGER_CHARS, longest);
    for (document, read) in [
        ("9".repeat(longest), true),
        ("9".repeat(longest + 1), false),
        (format!("-{}", "9".repeat(longest - 1)), true),
        (format!("-{}", "9".repeat(longest)), false),
        (
            format!(r#"{{"a":[1,{{"b":{}}}]}}"#, "9".repeat(longest)),
            true,
        ),
        (
            format!(r#"{{"a":[1,{{"b":{}}}]}}"#, "9".repeat(longest + 1)),
            false,
        ),
        // Only an integer is bounded: a float is read whatever its digits.
        (format!("0.{}", "1".repeat(longest + 1)), true),
        (format!("{}e-1100", "1".repeat(longest + 1)), true),
    ] {
        assert_eq!(
            wire::read(document.as_bytes()).is_ok(),
            read,
            "{} characters",
            document.len()
        );
    }
    for case in cases(&v["reads"], "reads") {
        let why = s(&case["why"]);
        let document = b64::decode_carried(s(&case["doc_b64"])).expect("base64");
        let read = wire::read(&document).unwrap_or_else(|why_not| panic!("{why}: {why_not:?}"));
        assert!(
            reads_as(read.value(), &case["value"]),
            "{why}: {} is not {}",
            read.value(),
            case["value"]
        );
        // A guest's own is handed on as text, and means the same there.
        let text = std::str::from_utf8(&document).expect("UTF-8");
        let kept = wire::Document::of(text).unwrap_or_else(|| panic!("{why}: no document"));
        let kept = serde_json::to_vec(&kept).expect("JSON");
        let of_it = wire::read(&kept).unwrap_or_else(|_| panic!("{why}: not read again"));
        assert!(reads_as(of_it.value(), &case["value"]), "{why}: as text");
        // The runner counts its values as CYFR's reader does.
        let values = wire::scan(&document).values;
        assert!(
            prima::json::read_carried(&document, values).is_ok(),
            "{why}"
        );
        assert_eq!(
            prima::json::read_carried(&document, values - 1),
            Err(prima::json::Unreadable::TooMany),
            "{why}"
        );
        // What the crate hands on reads as what it read.
        let handed_on = wire::to_bytes(read.value());
        let again = wire::read(&handed_on).expect("handed on, it reads");
        assert!(reads_as(again.value(), &case["value"]), "{why}: handed on");
    }
    for (section, refusal) in [
        ("refused", wire::Unread::Malformed),
        ("too_deep", wire::Unread::TooDeep),
    ] {
        for case in cases(&v[section], section) {
            let why = s(&case["why"]);
            let document = b64::decode_carried(s(&case["doc_b64"])).expect("base64");
            assert_eq!(wire::read(&document).err(), Some(refusal), "{why}");
            let text = std::str::from_utf8(&document).ok();
            let kept = text.and_then(wire::Document::of);
            assert!(kept.is_none(), "{why}: as text");
        }
    }
    for case in cases(&v["values"], "values") {
        let document = b64::decode_carried(s(&case["doc_b64"])).expect("base64");
        let values = wire::scan(&document).values as u64;
        assert_eq!(values, n(&case["values"]), "{}", case["why"]);
    }
    // A raw control byte in a member's name, which the scan refuses and the
    // parser does not.
    for document in [
        &b"\"a\tb\""[..],
        b"{\"a\tb\":1}",
        b"{\"x\":1,\n \"a\nb\":1}",
    ] {
        assert_eq!(wire::read(document).err(), Some(wire::Unread::Malformed));
    }
}

#[test]
fn wire_a_host_answers_numbers_keep_their_digits_and_only_an_exponent_is_respelled() {
    // The crate hands a number on as its text, its digits kept exactly: it
    // does not re-read a decimal as a double, and it takes an integer as
    // long as Prima's reader takes one (`wire_json.json`'s
    // `max_integer_chars`). Jason, which CYFR reads the runner's calls
    // with, rounds 1.00000000000000001 to 1.0 and reads 1e-400 as 0.0; the
    // text it reads so is the text written. Only an exponent is
    // respelled, and the value read back is the value written.
    let long = "9".repeat(MAX_INTEGER_CHARS);
    let op = Callback::ToolCall;
    let past = format!(r#"{{"v":5,"ok":{long}9}}"#);
    assert_eq!(
        answered(op, past.as_bytes()).err(),
        Some(host::Unanswered::Lost),
        "an integer past the bound is no answer, as Jason reads none"
    );
    for (written, handed_on) in [
        ("1.00000000000000001", "1.00000000000000001"),
        ("1e-400", "1e-400"),
        (long.as_str(), long.as_str()),
        ("-12345678901234567890123", "-12345678901234567890123"),
        ("1.50", "1.50"),
        ("-0.0", "-0.0"),
        // CYFR's host encoder writes this one (`opus`'s `host`).
        ("1.0e20", "1.0e+20"),
        ("1.0E20", "1.0e+20"),
        ("1E+20", "1e+20"),
        ("2.5E-3", "2.5e-3"),
        ("1.0e020", "1.0e+020"),
        ("0e0", "0e+0"),
    ] {
        let answer = format!(r#"{{"v":5,"ok":{written}}}"#);
        let reading = answered(op, answer.as_bytes()).expect("an answer");
        let out = reading_json(&reading)["ok"].to_string();
        assert_eq!(out, handed_on, "{written}");
        assert_eq!(exact(&out), exact(written), "{written}: the value changed");
    }
}

/// A JSON number's exact value: its sign, its digits without leading or
/// trailing zeros, and the power of ten they are scaled by; zero is one.
fn exact(number: &str) -> (bool, String, i64) {
    let (negative, unsigned) = match number.strip_prefix('-') {
        Some(rest) => (true, rest),
        None => (false, number),
    };
    let (mantissa, exponent) = match unsigned.split_once(['e', 'E']) {
        Some((mantissa, exponent)) => (
            mantissa,
            exponent
                .trim_start_matches('+')
                .parse::<i64>()
                .expect("an exponent"),
        ),
        None => (unsigned, 0),
    };
    let (whole, fraction) = mantissa.split_once('.').unwrap_or((mantissa, ""));
    let digits = format!("{whole}{fraction}");
    let significant = digits.trim_start_matches('0');
    if significant.is_empty() {
        return (false, "0".to_owned(), 0);
    }
    let trimmed = significant.trim_end_matches('0');
    let scale = exponent - fraction.len() as i64 + (significant.len() - trimmed.len()) as i64;
    (negative, trimmed.to_owned(), scale)
}

/// The deepest body a runner sends is the deepest that is read: a guest's
/// document a call carries, a child's or a tool's args, sits two levels into
/// its body (`crate::imports::invoke`), and a reagent's output, the
/// boundary's own text, nests no deeper than the component model's types.
#[test]
fn relay_the_deepest_body_a_runner_sends_is_the_deepest_that_is_read() {
    let mut args = Map::new();
    args.insert("action".to_owned(), serde_json::json!("search"));
    args.insert("args".to_owned(), Value::Object(Map::new()));
    args.insert("name".to_owned(), serde_json::json!("entry"));
    let around = wire::scan(wire::request_body("tool_call", &args).as_bytes()).depth - 1;
    assert_eq!(MAX_ARGUMENT_DEPTH + around, prima::json::MAX_DEPTH);
}

#[test]
fn relay_the_caps_and_the_codes_are_the_vectors() {
    let v = fixture("runner_relay.json");
    assert_eq!(relay::MAX_CALLS as u64, n(&v["max_calls"]));
    assert_eq!(relay::MAX_FETCHES as u64, n(&v["max_fetches"]));
    let places = &v["connection_places"];
    assert_eq!(relay::CONNECTION_PLACES as u64, n(&places["all"]));
    assert_eq!(relay::PLAIN_PLACES as u64, n(&places["plain"]));
    assert_eq!(relay::SECURED_PLACES as u64, n(&places["secured"]));
    let codes: Vec<&str> = cases(&v["codes"]["fetch_end"], "fetch_end")
        .iter()
        .map(|code| s(&code["code"]))
        .collect();
    assert_eq!(relay::FETCH_END_CODES.to_vec(), codes);
    // Each close code is of the form a close carries, and so is each of
    // the decoder's own.
    for code in cases(&v["codes"]["close"], "close") {
        assert!(relay::is_code(s(&code["code"])), "{code}");
    }
    for refusal in cases(&v["refusals"], "refusals") {
        let code = relay_refusal(refusal).close_code();
        assert!(
            cases(&v["codes"]["close"], "close")
                .iter()
                .any(|close| s(&close["code"]) == code),
            "{code} is no close code of the vectors"
        );
    }
}

#[test]
fn requests_every_fetch_end_code_answers_the_guest_in_a_type_of_its_interface() {
    use cyfr_runner::imports::http;
    let v = fixture("runner_relay.json");
    let types = fixture("guest_error.json");
    let fetch: Vec<&str> = cases(&types["fetch_types"], "fetch_types")
        .iter()
        .map(s)
        .collect();
    let limits = prima::locus::authority::Limits::default();
    let to = http::To {
        scheme: "https".to_owned(),
        host: "api.example.test".to_owned(),
    };
    for code in cases(&v["codes"]["fetch_end"], "fetch_end") {
        let code = s(&code["code"]);
        let answered = http::ended_with(code, &to, &limits);
        assert!(
            fetch.contains(&answered.kind.as_str()),
            "{code}: {answered:?}"
        );
        // A code the relay names is read as its rule, never as the
        // transport's failure it would name otherwise.
        assert_ne!(
            answered.message,
            cyfr_runner::words::http_failed(code),
            "{code} reads as a transport failure"
        );
    }
    // Every refusal a pin answers, CYFR's or the runner's own.
    for why in cyfr_runner::host::PIN_REFUSALS.iter().chain(&[
        "unavailable",
        "lost",
        "elsewhere",
        "expired",
    ]) {
        let answered = http::pin_refusal(why, &to);
        assert!(fetch.contains(&answered.kind.as_str()), "{why}");
        assert!(
            relay::FETCH_END_CODES.contains(&format!("pin_{why}").as_str()),
            "pin_{why} is no fetch_end code"
        );
    }
    // Every type the runner answers a request with is one the vector
    // lists for a request.
    let own: BTreeSet<&str> = http::Kind::ALL.iter().map(|kind| kind.name()).collect();
    let listed: BTreeSet<&str> = fetch.into_iter().collect();
    assert!(own.is_subset(&listed), "{:?}", own.difference(&listed));
}

#[test]
fn guest_error_the_kinds_the_runner_gives_a_call_itself_are_the_vectors() {
    // The kinds the runner names a refusal or failure with, as `words`
    // spells them, held to the vector's sections, so a kind renamed on
    // either side fails here: any import's before it reaches CYFR, each
    // interface's own, and a child's or tool's, which with those CYFR
    // alone renders and the runner hands on are the invoke types exactly.
    use cyfr_runner::words;
    let types = fixture("guest_error.json");
    let listed = |section: &Value, name: &str| -> BTreeSet<String> {
        cases(section, name)
            .iter()
            .map(|kind| s(kind).to_owned())
            .collect()
    };
    let named = |kinds: &[&str]| -> BTreeSet<String> {
        kinds.iter().map(|kind| (*kind).to_owned()).collect()
    };
    assert_eq!(
        listed(&types["any_types"], "any_types"),
        named(&[words::POSTS_KIND, words::ROOM_KIND])
    );
    let imports = &types["import_types"];
    let interfaces = [
        (
            "storage",
            named(&[
                words::TOO_LARGE_KIND,
                words::STORAGE_KIND,
                words::LINE_DENIED_KIND,
            ]),
        ),
        (
            "secrets",
            named(&[
                words::INVALID_KIND,
                words::CREDENTIALS_KIND,
                words::LINE_DENIED_KIND,
            ]),
        ),
        (
            "events",
            named(&[words::TOO_LARGE_KIND, words::DISPATCH_KIND]),
        ),
        ("clock", named(&[words::SLEEP_KIND])),
    ];
    for (interface, kinds) in &interfaces {
        assert_eq!(
            listed(&imports[*interface], interface),
            *kinds,
            "{interface}"
        );
    }
    assert_eq!(
        imports.as_object().map(serde_json::Map::len),
        Some(interfaces.len())
    );
    let invoke = listed(&types["invoke_types"], "invoke_types");
    let passed_on = listed(&types["invoke_passed_on"], "invoke_passed_on");
    let own = named(&[
        words::INVALID_KIND,
        words::TOO_LARGE_KIND,
        words::DISPATCH_KIND,
        words::CHILD_KIND,
    ]);
    assert!(own.is_disjoint(&passed_on), "{own:?} and {passed_on:?}");
    assert_eq!(
        own.union(&passed_on).cloned().collect::<BTreeSet<_>>(),
        invoke
    );
}

#[test]
fn requests_the_header_rosters_are_the_vectors() {
    use prima::net;
    let v = fixture("host_api.json");
    let names = |section: &Value, name: &str| -> Vec<String> {
        cases(section, name)
            .iter()
            .map(|name| s(name).to_owned())
            .collect()
    };
    let rosters = [
        (net::FRAMING_HEADERS.to_vec(), &v["framing_headers"]),
        (net::OVERRIDE_HEADERS.to_vec(), &v["override_headers"]),
        (net::OVERRIDE_PREFIXES.to_vec(), &v["override_prefixes"]),
        (net::CREDENTIAL_HEADERS.to_vec(), &v["credential_headers"]),
    ];
    for (roster, section) in rosters {
        assert_eq!(roster, names(section, "a header roster"));
    }
    let framing = net::is_framing_or_override;
    assert!(framing("Transfer-Encoding") && framing("X-Forwarded-For"));
    assert!(!framing("accept"));
}

#[test]
fn auth_every_attached_answers_frames_read_as_the_vectors_say() {
    use prima::locus::host_api::{Frame, Frames, MAX_FRAME_BYTES};
    use serde_json::json;
    let v = fixture("host_api.json");
    let seal = key(&v["keys"]["attempt_seal_hex"]);
    let cases_of = &v["frame_cases"];
    for case in cases(&cases_of["cases"], "cases") {
        let name = s(&case["name"]);
        let call_id = case
            .get("call_id")
            .map_or_else(|| s(&cases_of["call_id"]), s);
        let mut reader = Frames::new(&seal, call_id);
        let mut read = Vec::new();
        let mut error = Value::Null;
        for frame in cases(&case["frames"], "frames") {
            let bytes = hex_bytes(s(&frame["frame_hex"]));
            // A frame's length prefix is where the relay splits the stream,
            // refusing a length past
            // the bound as soon as it is in; the reader takes the kind
            // byte and sealed value the relay's `attached_frame` carries.
            let length = u32::from_be_bytes(bytes[..4].try_into().expect("a length")) as usize;
            if length > MAX_FRAME_BYTES {
                error = Value::String("frame_too_large".to_owned());
                break;
            }
            match reader.read(&bytes[4..]) {
                Ok(Frame::Head { status, headers }) => read.push(json!({"kind": "head",
                    "status": status,
                    "headers": headers.iter().map(|(n, v)| json!([n, v])).collect::<Vec<_>>()})),
                Ok(Frame::Chunk(body)) => read.push(json!({"kind": "chunk",
                    "body_b64": prima::b64::encode(&body)})),
                Ok(Frame::End) => read.push(json!({"kind": "end"})),
                Ok(Frame::Error { kind, message }) => {
                    read.push(json!({"kind": "error", "type": kind, "message": message}));
                }
                Err(refusal) => {
                    error = Value::String(snake(&format!("{refusal:?}")));
                    break;
                }
            }
        }
        assert_eq!(
            json!({"read": read, "error": error}),
            json!({"read": case["expect"]["read"], "error": case["expect"]["error"]}),
            "{name}"
        );
    }
}

fn hex_bytes(text: &str) -> Vec<u8> {
    (0..text.len())
        .step_by(2)
        .map(|at| u8::from_str_radix(&text[at..at + 2], 16).expect("hex"))
        .collect()
}

fn snake(name: &str) -> String {
    let mut out = String::new();
    for (index, c) in name.chars().enumerate() {
        if c.is_ascii_uppercase() && index > 0 {
            out.push('_');
        }
        out.push(c.to_ascii_lowercase());
    }
    out
}

#[test]
fn requests_a_pin_is_read_as_prima_reads_one() {
    use cyfr_runner::imports::http::read_pin;
    let v = fixture("host_api.json");
    let cases = &v["pin_answer_refusals"];
    assert!(read_pin(&cases["pin"]).is_some());
    assert!(cases_of(&cases["reads"]).len() >= 13, "the pins read");
    assert!(cases_of(&cases["refusals"]).len() >= 36, "the pins refused");
    for case in cases_of(&cases["reads"]) {
        assert!(read_pin(&case["pin"]).is_some(), "{}", case["why"]);
    }
    for case in cases_of(&cases["refusals"]) {
        assert!(read_pin(&case["pin"]).is_none(), "{}", case["why"]);
    }
}

fn cases_of(value: &Value) -> &Vec<Value> {
    value.as_array().expect("a list of cases")
}
