// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The wire against `brain_wire.json`, which every driver is held to: each
//! message member by member, each line that reads as what it says, and each
//! that does not for its reason.

use std::collections::{BTreeMap, BTreeSet};

use prima::testkit::{Vectors, cases, integer, text, vectors};
use proptest::prelude::*;
use serde_json::{Map, Value, json};

use super::command::{
    Block, Command, MAX_TOOLS_BYTES, Media, Post, Query, Tool, post_uuid, tools_bytes,
};
use super::event::{Account, Ending, Event, FailureKind, Native, Offer, Phase, Standing, Stop};
use super::question::{FieldType, Format, Offered, OutcomeKind, QuestionKind, ToolKind};
use super::reason::reason;
use super::value::{Id, MAX_VERSION_BYTES, program_version};
use super::*;
use crate::locus::members::Typed;

/// The most entries of one list.
const MAX_LIST: usize = <Id as Typed>::LISTED;

fn wire() -> Vectors {
    vectors("brain_wire")
}

/// What `line` says, read as `from`'s and written again.
fn read(from: &str, line: &str) -> Result<String, Unread> {
    match from {
        "holder" => Command::read(line.as_bytes()).map(|command| command.line().unwrap()),
        "driver" => Event::read(line.as_bytes()).map(|event| event.line()),
        _ => panic!("nobody is {from}"),
    }
}

fn value(line: &str) -> Value {
    serde_json::from_str(line).unwrap()
}

/// The messages of each side, by who says them.
const SIDES: [(&str, &str); 2] = [("commands", "holder"), ("events", "driver")];

#[test]
fn every_section_is_read() {
    let read = [
        "version",
        "max_line_bytes",
        "max_line_values",
        "max_id_bytes",
        "max_list",
        "max_detail_bytes",
        "max_question_bytes",
        "max_options",
        "max_path_bytes",
        "max_headers",
        "max_headers_bytes",
        "max_data_bytes",
        "max_request_bytes",
        "max_requests",
        "reason_cut",
        "version_wait_ms",
        "update_wait_ms",
        "status_wait_ms",
        "config",
        "counts",
        "accountings",
        "stops",
        "phases",
        "accounts",
        "asks",
        "programs",
        "changes",
        "offers",
        "sign_in_word",
        "error_types",
        "refusals",
        "providers",
        "methods",
        "unsents",
        "blocks",
        "media_types",
        "kinds",
        "question_kinds",
        "option_kinds",
        "field_types",
        "formats",
        "outcomes",
        "native",
        "endings",
        "tools",
        "commands",
        "events",
        "uuid",
        "read",
        "refuse",
        "program_version",
    ];
    wire().assert_sections(&read, &[]);
}

#[test]
fn the_bounds_are_the_vectors() {
    let wire = wire();
    let bound = |name: &str| integer(wire.section(name));
    let bytes = |name: &str| usize::try_from(bound(name)).unwrap();
    assert_eq!(bound("version"), VERSION);
    assert_eq!(bytes("max_line_bytes"), MAX_LINE_BYTES);
    assert_eq!(bytes("max_line_values"), MAX_LINE_VALUES);
    assert_eq!(bytes("max_id_bytes"), MAX_ID_BYTES);
    assert_eq!(bytes("max_list"), MAX_LIST);
    assert_eq!(bytes("max_detail_bytes"), MAX_DETAIL_BYTES);
    assert_eq!(bytes("max_question_bytes"), MAX_QUESTION_BYTES);
    assert_eq!(bytes("max_options"), MAX_OPTIONS);
    assert_eq!(bound("version_wait_ms"), VERSION_WAIT_MS);
    assert_eq!(bound("update_wait_ms"), UPDATE_WAIT_MS);
    assert_eq!(bound("status_wait_ms"), STATUS_WAIT_MS);
    assert_eq!(text(wire.section("sign_in_word")), SIGN_IN_WORD);
    let id = Id::new("u").unwrap();
    let within = |command: Command| command.answered_within_ms();
    let query = || Query {
        id: id.clone(),
        keys: None,
    };
    assert_eq!(within(Command::Status(query())), Some(STATUS_WAIT_MS));
    let update = 2 * VERSION_WAIT_MS + UPDATE_WAIT_MS;
    assert_eq!(within(Command::Update(id.clone())), Some(update));
    assert_eq!(within(Command::Models(query())), None);
    assert_eq!(bytes("max_path_bytes"), relay::MAX_PATH_BYTES);
    assert_eq!(bytes("max_headers"), relay::MAX_HEADERS);
    assert_eq!(bytes("max_headers_bytes"), relay::MAX_HEADERS_BYTES);
    assert_eq!(bytes("max_data_bytes"), relay::MAX_DATA_BYTES);
    assert_eq!(bound("max_request_bytes"), relay::MAX_REQUEST_BYTES);
    assert_eq!(bytes("max_requests"), relay::MAX_REQUESTS);
}

/// Each word of a vocabulary is the vectors', in their order, and no other
/// is read.
#[test]
fn the_vocabularies_are_the_vectors() {
    let wire = wire();
    macro_rules! same {
        ($($section:literal: $name:ty,)+) => {$(
            let words: Vec<_> = <$name>::ALL.iter().map(|it| it.word()).collect();
            assert_eq!(words, wire.texts($section), $section);
        )+};
    }
    same! {
        "stops": Stop,
        "phases": Phase,
        "offers": Offer,
        "error_types": FailureKind,
        "kinds": ToolKind,
        "question_kinds": QuestionKind,
        "option_kinds": Offered,
        "field_types": FieldType,
        "formats": Format,
        "outcomes": OutcomeKind,
        "endings": Ending,
        "accountings": super::event::Accounting,
        "accounts": super::event::AccountWord,
        "programs": super::event::ProgramWord,
        "changes": super::event::Change,
        "refusals": super::event::Why,
        "providers": relay::Provider,
        "methods": relay::Verb,
        "unsents": relay::Unsent,
    }
    let media = wire.section("media_types").as_object().unwrap();
    let mut listed = Vec::new();
    for (kind, types) in media {
        for of in cases(types) {
            let block = json!({"type": kind, "media_type": of, "data": ""});
            assert!(block_of(&block).is_some(), "{kind} {of}");
            listed.push(text(of));
        }
    }
    let mut ours: Vec<_> = Media::ALL.iter().map(|media| media.word()).collect();
    ours.sort_unstable();
    listed.sort_unstable();
    assert_eq!(ours, listed);
    // Each is a picture or a document, and never the other.
    for (kind, of) in [("image", "application/pdf"), ("document", "image/png")] {
        let block = json!({"type": kind, "media_type": of, "data": ""});
        assert!(block_of(&block).is_none(), "{kind} {of}");
    }
    for block in wire.cases("blocks") {
        let read = block_of(block).unwrap();
        assert_eq!(value(&prima::json::write(&read.write())), *block);
    }
}

fn block_of(block: &Value) -> Option<Block> {
    Block::read(prima::json::read(block.to_string().as_bytes()).unwrap())
}

/// The members a value of the vectors' type `of` may be, and some it may
/// not.
fn of_type(wire: &Vectors, of: &str) -> (Vec<Value>, Vec<Value>) {
    let long = |bytes: usize| "x".repeat(bytes);
    let words = |section: &str| -> Vec<Value> { wire.cases(section).to_vec() };
    let list = |item: Value, most: usize| vec![json!([]), json!(vec![item; most])];
    let id = |bytes| json!(long(bytes));
    let (good, bad) = match of {
        "count" => (
            vec![json!(0), json!(u64::MAX)],
            vec![json!(-1), json!(1.0), json!("1")],
        ),
        "boolean" => (
            vec![json!(true), json!(false)],
            vec![json!("true"), json!(0)],
        ),
        "string" => (vec![json!(""), json!("a\nb")], vec![json!(1), json!([])]),
        "object" => (
            vec![json!({}), json!({"a": [1]})],
            vec![json!([]), json!("{}")],
        ),
        "id" => (
            vec![id(1), id(MAX_ID_BYTES), json!("a\nb")],
            vec![
                id(0),
                id(MAX_ID_BYTES + 1),
                json!("é".repeat(MAX_ID_BYTES / 2 + 1)),
                json!(7),
            ],
        ),
        "ids" => (
            list(id(1), MAX_LIST),
            vec![json!(vec!["a"; MAX_LIST + 1]), json!([""]), json!("a")],
        ),
        "detail" => (
            vec![id(0), id(MAX_DETAIL_BYTES)],
            vec![id(MAX_DETAIL_BYTES + 1), json!(1)],
        ),
        "text" => (
            vec![id(0), id(MAX_QUESTION_BYTES)],
            vec![id(MAX_QUESTION_BYTES + 1), json!(1)],
        ),
        "plan" => (
            vec![json!("Pro 5_x-2"), id(32)],
            vec![id(0), id(33), json!("a@b.c"), json!("é")],
        ),
        "phase" => (words("phases"), vec![json!("running")]),
        "kind" => (words("kinds"), vec![json!("execute")]),
        "error_type" => (words("error_types"), vec![json!("secret_denied")]),
        "stop" => (words("stops"), vec![json!("tool_use")]),
        "why" => (words("endings"), vec![json!("Error: ENOENT")]),
        "signed_out" => (
            vec![json!("signed_out")],
            vec![json!("signed_in"), json!(true)],
        ),
        "offers" => (
            vec![json!([]), json!(["install"]), json!(["update", "install"])],
            vec![
                json!(["update", "update"]),
                json!(["sign_in"]),
                json!("update"),
            ],
        ),
        // Words that say which members stand beside them: the reads and the
        // refusals of the vectors hold each.
        "refusal" => (vec![], vec![json!("declined"), json!(1)]),
        "accounting" => (vec![], vec![json!("estimated")]),
        "account" => (vec![], vec![json!("maybe")]),
        "program" => (vec![], vec![json!("sleeping")]),
        "change" => (vec![], vec![json!("later")]),
        "question_kind" => (vec![], vec![json!("form ")]),
        "outcome" => (vec![], vec![json!("later")]),
        "config" => (
            vec![
                json!({}),
                json!({"model": "", "effort": "high", "access": "default"}),
            ],
            vec![json!({"model": 1}), json!({"tools": "all"}), json!([])],
        ),
        "content" => {
            let block = json!({"type": "text", "text": "a"});
            let more = json!({"type": "text", "text": "a", "id": "b"});
            let bad = vec![
                json!([more]),
                json!(["a"]),
                json!(vec![&block; MAX_LIST + 1]),
            ];
            (list(block, MAX_LIST), bad)
        }
        "tools" => {
            let tool =
                |name: usize| json!({"name": long(name), "description": "", "parameters": {}});
            let more = json!({"name": "a", "description": "", "parameters": {}, "strict": true});
            let bad = [json!([tool(0)]), json!([tool(129)]), json!([more])];
            (list(tool(128), MAX_LIST), bad.to_vec())
        }
        "models" => {
            let model = json!({"id": "m", "name": "", "efforts": [""]});
            let bad = vec![
                json!([{"id": "m", "name": ""}]),
                json!([{"id": "", "name": "", "efforts": []}]),
                json!([{"id": "m", "name": "", "efforts": [1]}]),
            ];
            (list(model, MAX_LIST), bad)
        }
        "choices" => {
            let bad = vec![
                json!([{"id": "m"}]),
                json!([{"id": "m", "name": "", "is": 1}]),
            ];
            (list(json!({"id": "m", "name": ""}), MAX_LIST), bad)
        }
        "model_counts" => {
            let counts: Map<_, _> = counted(wire)
                .map(|name| (name.to_owned(), json!(1)))
                .collect();
            let mut fewer = counts.clone();
            fewer.remove("input_tokens");
            let mut more = counts.clone();
            more.insert("reasoning_tokens".to_owned(), json!(1));
            let of = |counts: &Map<String, Value>| json!({"model": "m", "counts": counts});
            let bad = vec![json!([of(&fewer)]), json!([of(&more)]), json!([counts])];
            (list(of(&counts), 3), bad)
        }
        "from" => (
            vec![json!({"name": "Docs", "text": ""})],
            vec![
                json!({"name": "", "text": ""}),
                json!({"name": "Docs"}),
                json!("Docs"),
            ],
        ),
        "keys" => (
            vec![json!([]), json!(["anthropic"]), json!(["xai", "openai"])],
            vec![
                json!(["xai", "xai"]),
                json!(["other"]),
                json!("xai"),
                json!({}),
            ],
        ),
        "provider" => (words("providers"), vec![json!("other"), json!(["xai"])]),
        "method" => (words("methods"), vec![json!("get"), json!("PUT")]),
        "unsent" => (words("unsents"), vec![json!("late")]),
        "path" => {
            let of = |bytes: usize| json!(format!("/{}", long(bytes - 1)));
            let good = vec![json!("/"), json!("/a?b=c%20"), of(relay::MAX_PATH_BYTES)];
            let bad = ["", "a", "//\\", "/a b", "/a#b", "/é", "/a\nb"];
            let past = vec![of(relay::MAX_PATH_BYTES + 1), json!(1)];
            (good, [bad.map(|it| json!(it)).to_vec(), past].concat())
        }
        "status" => (
            vec![json!(200), json!(599)],
            vec![json!(199), json!(600), json!("200")],
        ),
        "data" => {
            let of = |bytes: usize| json!(prima::b64::encode(&vec![7; bytes]));
            let bad = vec![json!(""), json!("AA="), json!("A\nA="), json!(1)];
            let past = vec![of(relay::MAX_DATA_BYTES + 1)];
            (vec![of(1), of(relay::MAX_DATA_BYTES)], [bad, past].concat())
        }
        "headers" => {
            let of = |name: &str, value: &str| json!({ "name": name, "value": value });
            let most = relay::MAX_HEADERS_BYTES - 1;
            let good = vec![
                json!([]),
                json!(vec![of("a", "b"); relay::MAX_HEADERS]),
                json!([of("a", &long(most))]),
                json!([of("a_b-1", "\t ~")]),
            ];
            let bad = vec![
                json!(vec![of("a", "b"); relay::MAX_HEADERS + 1]),
                json!([of("a", &long(most + 1))]),
                json!([of("", "b")]),
                json!([of("A", "b")]),
                json!([of("a:", "b")]),
                json!([of(&long(129), "b")]),
                json!([of("a", "é")]),
                json!([of("a", "b\r")]),
                json!([["a", "b"]]),
                json!([{ "name": "a" }]),
            ];
            (good, bad)
        }
        "options" | "form" | "about" => (vec![], vec![json!(null), json!(1), json!([]), json!({})]),
        _ => panic!("no value of the type {of}"),
    };
    (good, [bad, vec![Value::Null]].concat())
}

fn counted(wire: &Vectors) -> impl Iterator<Item = &'static str> {
    wire.texts("counts").into_iter()
}

/// The lines the vectors give of each message: its example, and those that
/// read.
fn said(wire: &Vectors, section: &str, from: &str) -> BTreeMap<String, Vec<Value>> {
    let messages = wire.section(section).as_object().unwrap();
    let examples = messages
        .iter()
        .map(|(name, message)| (name.clone(), vec![message["example"].clone()]));
    let mut said: BTreeMap<_, _> = examples.collect();
    for case in wire
        .cases("read")
        .iter()
        .filter(|case| case["from"] == from)
    {
        let of = said.get_mut(text(&case["reads"]["t"])).unwrap();
        of.push(case["reads"].clone());
    }
    said
}

/// Every message is the vectors': it reads with the members they give it
/// and with no other, each always there or not as they say, and each of its
/// type.
#[test]
fn every_message_is_the_vectors_member_by_member() {
    let wire = wire();
    let config = wire.section("config").as_object().unwrap();
    assert!(config.values().all(|of| of == "string"));
    assert!(config.keys().eq(["access", "effort", "model"]));
    let mut names = BTreeSet::from(["thread".to_owned()]);
    for (section, _) in SIDES {
        for message in wire.section(section).as_object().unwrap().values() {
            names.extend(message["types"].as_object().unwrap().keys().cloned());
        }
    }
    for (section, from) in SIDES {
        let messages = wire.section(section).as_object().unwrap();
        for (name, lines) in said(&wire, section, from) {
            let message = &messages[&name];
            let list = |of: &str| -> Vec<&str> {
                message[of].as_array().unwrap().iter().map(text).collect()
            };
            let (always, may) = (list("fields"), list("optional"));
            let types = message["types"].as_object().unwrap();
            for line in &lines {
                let written = read(from, &line.to_string());
                assert_eq!(
                    written.map(|line| value(&line)).as_ref(),
                    Ok(line),
                    "{name}"
                );
                let members = line.as_object().unwrap();
                for (member, _) in members.iter().filter(|(member, _)| *member != "t") {
                    let mut without = members.clone();
                    without.remove(member);
                    let read_so = read(from, &Value::Object(without).to_string());
                    if always.contains(&&**member) {
                        assert_eq!(read_so, Err(Unread::Unreadable), "{name} without {member}");
                    } else {
                        assert!(may.contains(&&**member), "{name} with {member}");
                    }
                    let (mut good, bad) = of_type(&wire, text(&types[member]));
                    // The two versions of one that changed nothing are one.
                    if line["change"] == "unchanged" && *member != "id" {
                        good.clear();
                    }
                    let with = |other: &Value| {
                        let mut members = members.clone();
                        members.insert(member.clone(), other.clone());
                        read(from, &Value::Object(members).to_string())
                    };
                    for other in good {
                        let read = with(&other).map(|line| value(&line)[member].clone());
                        assert_eq!(read, Ok(other), "{name}'s {member}");
                    }
                    for other in bad {
                        let read = with(&other);
                        assert_eq!(read, Err(Unread::Unreadable), "{name}'s {member}: {other}");
                    }
                }
                // A member of another message is none of this one's.
                let others = names
                    .iter()
                    .filter(|other| !always.contains(&&***other) && !may.contains(&&***other));
                for other in others {
                    let mut more = members.clone();
                    more.insert(other.clone(), json!("a"));
                    let read = read(from, &Value::Object(more).to_string());
                    assert_eq!(read, Err(Unread::Unreadable), "{name} with {other}");
                }
            }
            // Whatever may be left out stands in some line of theirs, but for
            // a post's context, which is content as its content is.
            for member in may {
                let is_shown = lines.iter().any(|line| line.get(member).is_some());
                assert!(
                    is_shown || (&*name, member) == ("post", "context"),
                    "{name}: {member}"
                );
            }
        }
    }
    let post = json!({"t": "post", "id": "p", "work": "w", "content": [], "context": []});
    assert_eq!(value(&read("holder", &post.to_string()).unwrap()), post);
}

/// No message of one side is one of the other's but by the name they
/// share, and each line reads as the vectors say.
#[test]
fn every_line_reads_as_the_vectors_say() {
    let wire = wire();
    for case in wire.cases("read") {
        let name = text(&case["name"]);
        let read = read(text(&case["from"]), text(&case["line"]));
        assert_eq!(
            read.map(|line| value(&line)),
            Ok(case["reads"].clone()),
            "{name}"
        );
    }
    for (section, from) in SIDES {
        let other = SIDES.iter().find(|(_, side)| *side != from).unwrap();
        let theirs = wire.section(other.0).as_object().unwrap();
        for (name, message) in wire.section(section).as_object().unwrap() {
            if !theirs.contains_key(name) {
                let read = read(other.1, &message["example"].to_string());
                assert_eq!(read, Err(Unread::Unknown), "{name}");
            }
        }
    }
}

#[test]
fn every_line_the_vectors_refuse_is_refused_for_its_reason() {
    for case in wire().cases("refuse") {
        let line = match case.get("line") {
            Some(line) => text(line).to_owned(),
            None => long_line(usize::try_from(integer(&case["line_bytes"])).unwrap()),
        };
        let refused = read(text(&case["from"]), &line).unwrap_err();
        assert_eq!(refused.word(), text(&case["reason"]), "{}", case["name"]);
    }
    // One of the most bytes reads.
    assert!(read("driver", &long_line(MAX_LINE_BYTES)).is_ok());
}

/// A call is read with as much as its driver writes of one, and past that it
/// is known for what it is.
#[test]
fn every_ask_the_vectors_say_reads_does() {
    for case in wire().cases("asks") {
        let of = |name: &str| case.get(name).map(|it| integer(it) as usize);
        let much = match (of("values"), of("depth")) {
            // The line, its five members and the arguments' one.
            (Some(values), _) => format!("[{}]", vec!["0"; values - 7].join(",")),
            (_, depth) => {
                let within = depth.unwrap() - 2;
                format!("{}{}", "[".repeat(within), "]".repeat(within))
            }
        };
        let ask = r#"{"t":"ask","gen":1,"ask":"a","name":"run_start","arguments":{"a":"#;
        let read = read("driver", &format!("{ask}{much}}}}}")).map(drop);
        let reads = case["reads"].as_bool().unwrap();
        let expected = if reads { Ok(()) } else { Err(Unread::TooLarge) };
        assert_eq!(read, expected, "{}", case["name"]);
    }
}

/// A line of `bytes` that says something.
fn long_line(bytes: usize) -> String {
    let (before, after) = (r#"{"t":"said","gen":0,"message":"m","text":""#, "\"}");
    let line = format!(
        "{before}{}{after}",
        "x".repeat(bytes - before.len() - after.len())
    );
    assert_eq!(line.len(), bytes);
    line
}

/// What two readers could take two ways is no line, whatever either would
/// make of it.
#[test]
fn a_line_that_could_be_read_two_ways_is_refused() {
    for line in [
        &br#"{"t":"accepted","id":"a","id":"b"}"#[..],
        br#"{"t":"accepted","t":"later","id":"a"}"#,
        b"{\"t\":\"accepted\",\"id\":\"\xff\"}",
        br#"{"t":"accepted","id":"\ud800"}"#,
        b"",
        b"null",
        br#"{"id":"a"}"#,
        br#"{"t":1,"id":"a"}"#,
    ] {
        assert_eq!(Event::read(line), Err(Unread::Unreadable));
    }
}

/// The events of the program's own are those the vectors name.
#[test]
fn the_native_events_are_the_vectors() {
    let wire = wire();
    let native = wire.texts("native");
    for (name, message) in wire.section("events").as_object().unwrap() {
        let event = Event::read(message["example"].to_string().as_bytes()).unwrap();
        let is_native = matches!(event, Event::Native { .. });
        assert_eq!(is_native, native.contains(&&**name), "{name}");
        assert_eq!(event.name(), name);
    }
}

/// A vector's tool: its description, where it names a text and how many
/// times, and that many letters as its parameters' own.
fn tool(case: &Value, pad: Option<&Value>) -> Tool {
    let mut tool = case.clone();
    if let Some(description) = case.get("description").and_then(Value::as_array) {
        let times = usize::try_from(integer(&description[1])).unwrap();
        tool["tool"]["description"] = json!(text(&description[0]).repeat(times));
    }
    if let Some(pad) = pad {
        let pad = usize::try_from(integer(pad)).unwrap();
        tool["tool"]["parameters"]["description"] = json!("y".repeat(pad));
    }
    let tool = prima::json::read(tool["tool"].to_string().as_bytes()).unwrap();
    Tool::read(tool).unwrap()
}

#[test]
fn tools_take_the_bytes_the_vectors_say_and_no_start_names_more_than_fit() {
    let tools = wire().section("tools").clone();
    let members = tools.as_object().unwrap().keys();
    assert!(members.eq(["cases", "lists", "max_tools_bytes"]));
    let bytes = |value: &Value| usize::try_from(integer(value)).unwrap();
    assert_eq!(bytes(&tools["max_tools_bytes"]), MAX_TOOLS_BYTES);
    for case in cases(&tools["cases"]) {
        let taken = tools_bytes(&vec![tool(case, case.get("pad"))]);
        assert_eq!(taken, bytes(&case["tools_bytes"]), "{}", case["name"]);
    }
    let bare = json!({"tool": {"name": "t", "description": "", "parameters": {}}});
    for list in cases(&tools["lists"]) {
        let pads = cases(&list["pads"]);
        let tools: Vec<Tool> = pads.iter().map(|pad| tool(&bare, Some(pad))).collect();
        assert_eq!(
            tools_bytes(&tools),
            bytes(&list["tools_bytes"]),
            "{}",
            list["name"]
        );
        let start = Command::Start(super::command::Start {
            generation: 1,
            config: super::command::Config {
                model: None,
                effort: None,
                access: None,
            },
            session: None,
            system: None,
            pending: None,
            tools: Some(tools),
            keys: None,
        });
        assert_eq!(
            start.line().is_ok(),
            list["fits"] == true,
            "{}",
            list["name"]
        );
    }
}

#[test]
fn a_post_s_uuid_is_the_vectors() {
    let uuid = wire().section("uuid").clone();
    for case in cases(&uuid["cases"]) {
        let id = Id::new(text(&case["id"])).unwrap();
        assert_eq!(post_uuid(&id), text(&case["uuid"]));
        let of = format!("{}{}", text(&uuid["prefix"]), text(&case["id"]));
        let digest = prima::digest::Digest::of(of.as_bytes()).hex();
        assert_eq!(
            post_uuid(&id)[..13],
            format!("{}-{}", &digest[..8], &digest[8..12])
        );
    }
}

#[test]
fn a_reason_is_cut_as_the_vectors_say() {
    for case in cases(&wire().section("reason_cut")["examples"]) {
        let bound = usize::try_from(integer(&case["bound"])).unwrap();
        let cut = reason(text(&case["kind"]), text(&case["words"]), bound);
        assert_eq!(cut, text(&case["reason"]));
        assert!(cut.len() <= bound, "{cut}");
    }
}

#[test]
fn a_program_s_version_is_the_vectors_grammar() {
    let version = wire().section("program_version").clone();
    let pattern = r"^([0-9]+)\.([0-9]+)\.([0-9]+)[A-Za-z0-9.+-]*\z";
    assert_eq!(text(&version["pattern"]), pattern);
    assert_eq!(integer(&version["max_bytes"]), MAX_VERSION_BYTES as u64);
    for word in cases(&version["valid"]).iter().map(text) {
        assert_eq!(program_version(word), Some(word));
    }
    for word in cases(&version["invalid"]).iter().map(text) {
        assert_eq!(program_version(word), None, "{word}");
    }
    for word in ["", "1.2.", "1..2", ".1.2.3", "1.2.3\n", " 1.2.3"] {
        assert_eq!(program_version(word), None, "{word}");
    }
}

/// What a person is shown of a line is the text the program wrote, but for a
/// version, which is shown only where it is one.
#[test]
fn the_texts_of_a_line_are_as_they_were_written() {
    let wire = wire();
    let example = |section: &str, name: &str| wire.section(section)[name]["example"].clone();
    let event = |line: &Value| Event::read(line.to_string().as_bytes()).unwrap();
    let start = example("commands", "start");
    let Ok(Command::Start(read)) = Command::read(start.to_string().as_bytes()) else {
        panic!("a start reads");
    };
    let tools = read.tools.unwrap();
    assert_eq!(tools[0].name.as_str(), start["tools"][0]["name"]);
    let own = example("events", "own");
    let Event::Native {
        what: Native::Own(run),
        ..
    } = event(&own)
    else {
        panic!("a run reads");
    };
    assert_eq!(run.detail.unwrap().as_str(), own["detail"]);
    let mut status = example("events", "status");
    for (version, shown) in [("0.179.0", Some("0.179.0")), ("key=SAMPLE-ONLY", None)] {
        status["version"] = json!(version);
        let Event::Status(read) = event(&status) else {
            panic!("a status reads");
        };
        let Standing::Available(version) = &read.program else {
            panic!("it is available");
        };
        assert_eq!(version.number(), shown);
        let Some(Account::SignedIn { plan: Some(plan) }) = &read.account else {
            panic!("it is signed in");
        };
        assert_eq!(plan.as_str(), status["plan"]);
    }
}

/// What anybody said is in no log: nothing of the wire prints it.
#[test]
fn nothing_prints_what_a_line_says() {
    let wire = wire();
    let holds = |shown: String, line: &Value| {
        let mut waiting = vec![line];
        while let Some(value) = waiting.pop() {
            match value {
                Value::String(said) if said.len() > 3 => {
                    // A word of the wire's own says nothing of anybody.
                    let is_word = !said.contains(['-', ' ', '.', '_']) || shown.contains("the ");
                    assert!(is_word || !shown.contains(&**said), "{shown}");
                }
                Value::Array(items) => waiting.extend(items),
                Value::Object(members) => waiting.extend(members.values()),
                _ => {}
            }
        }
    };
    for (section, from) in SIDES {
        for message in wire.section(section).as_object().unwrap().values() {
            let line = message["example"].to_string();
            let shown = match from {
                "holder" => format!("{:?}", Command::read(line.as_bytes()).unwrap()),
                _ => match Event::read(line.as_bytes()).unwrap() {
                    Event::Native { what, .. } => match what {
                        Native::Usage(usage) => format!("{usage:?}"),
                        what => format!("{what:?}"),
                    },
                    Event::Status(status) => format!("{status:?}"),
                    Event::Updated { did, .. } => format!("{did:?}"),
                    event => format!("{event:?}"),
                },
            };
            holds(shown, &message["example"]);
        }
    }
}

fn id() -> impl Strategy<Value = Id> {
    "[ -~é\n]{1,24}".prop_map(|text| Id::new(text).unwrap())
}

/// Any text a line may carry, and none that is a line's own.
fn words() -> impl Strategy<Value = String> {
    prop::collection::vec(any::<char>(), 0..60).prop_map(String::from_iter)
}

/// Lines the vectors give, each of its members a letter or two away from
/// what it was.
fn near() -> impl Strategy<Value = Vec<u8>> {
    let wire = wire();
    let lines: Vec<String> = SIDES
        .iter()
        .flat_map(|(section, from)| said(&wire, section, from))
        .flat_map(|(_, lines)| lines)
        .map(|line| line.to_string())
        .filter(|line| line.len() < 2_000)
        .collect();
    let edits = prop::collection::vec((any::<prop::sample::Index>(), any::<u8>(), 0..3_u8), 0..6);
    (prop::sample::select(lines), edits).prop_map(|(line, edits)| {
        let mut line = line.into_bytes();
        for (at, byte, how) in edits {
            let at = at.index(line.len());
            match how {
                0 => line[at] = byte,
                1 => line.insert(at, byte),
                _ if line.len() > 1 => {
                    line.remove(at);
                }
                _ => {}
            }
        }
        line
    })
}

proptest! {
    /// No line does anything but read or be refused, and what reads is
    /// written as a line that reads the same.
    #[test]
    fn any_line_reads_or_is_refused(line in prop_oneof![
        near(),
        prop::collection::vec(any::<u8>(), 0..200),
    ]) {
        if let Ok(event) = Event::read(&line) {
            prop_assert!(Event::read(event.line().as_bytes()).as_ref() == Ok(&event));
        }
        if let Ok(command) = Command::read(&line) {
            let line = command.line().unwrap();
            prop_assert!(Command::read(line.as_bytes()).as_ref() == Ok(&command));
        }
    }

    /// Whatever a person writes is one line, and reaches the program as it
    /// was written.
    #[test]
    fn what_a_post_says_is_one_line(id in id(), work in id(), said in words(), before in words()) {
        let post = Command::Post(Post {
            id,
            work,
            content: vec![Block::Text(said)],
            context: Some(vec![Block::Text(before)]),
        });
        let line = post.line().unwrap();
        prop_assert!(!line.contains('\n'));
        prop_assert!(Command::read(line.as_bytes()).as_ref() == Ok(&post));
    }

    /// A reason is within its bound, plain, and ends as the program did.
    #[test]
    fn any_words_make_a_reason_within_its_bound(said in words(), bound in 40_usize..200) {
        let cut = reason("It failed", &said, bound);
        prop_assert!(cut.len() <= bound);
        prop_assert!(cut.starts_with("It failed"));
        let plain = |character: char| matches!(character, '\n' | '\t') || !character.is_control();
        prop_assert!(cut.chars().all(plain));
    }
}
