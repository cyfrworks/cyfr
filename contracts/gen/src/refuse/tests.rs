// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A planted violation of every rule, and what refuses it.

use serde_json::{Map, json};

use super::*;
use crate::authority::Authority;
use crate::load;

fn schema() -> Value {
    serde_json::from_str(include_str!("../../../schema/catalog.schema.json")).unwrap()
}

/// The tables of authority, as the tree has them.
fn tables() -> Value {
    serde_json::from_str(&load::tables(&load::root().unwrap()).unwrap()).unwrap()
}

fn authority() -> Authority {
    load::authority(&schema(), &tables()).unwrap()
}

/// The same tables, which also sign `name` for under `row`.
fn signing(name: &str, row: &str) -> Value {
    let mut tables = tables();
    let rows = tables["fresh"].as_array_mut().unwrap();
    let held = rows.iter_mut().find(|held| held["row"] == row).unwrap();
    let signed = held["operations"].as_array_mut().unwrap();
    signed.push(json!({ "name": name, "kernel_only": false }));
    tables
}

/// A family that is not refused, with one operation and one stream.
fn base() -> Value {
    json!({
        "family": "thread",
        "owner": "aqua",
        "operations": { "thread.rename": {
            "summary": "Rename a thread.",
            "effect": "write",
            "planes": ["external"],
            "caller": "person",
            "scope": "thread",
            "kernel_only": false,
            "replay": "keyed",
            "resource": { "arg": "thread", "kind": "thread" },
            "args": {
                "type": "object",
                "additionalProperties": false,
                "required": ["thread"],
                "properties": {
                    "thread": { "$ref": "#/$defs/ThreadRef" },
                    "title": { "type": "string", "maxLength": 80 }
                }
            },
            "answers": { "renamed": {
                "type": "object", "additionalProperties": false, "properties": {}
            } },
            "comes_to": { "renamed": "done" },
            "words": { "title": "Rename", "labels": { "title": "Name" } }
        } },
        "streams": { "thread.events": {
            "summary": "What happens in a thread.",
            "subject": {
                "type": "object",
                "additionalProperties": false,
                "required": ["thread"],
                "properties": { "thread": { "$ref": "#/$defs/ThreadRef" } }
            },
            "item": { "$ref": "#/$defs/Event" },
            "lane": "interactive",
            "kind": "journal",
            "replay_window": { "items": 10 },
            "planes": ["external"],
            "caller": "any",
            "scope": "thread",
            "kernel_only": false
        } },
        "$defs": {
            "ThreadRef": {
                "type": "string", "maxLength": 40, "x-rust": "prima::ThreadRef",
                "examples": ["thr_01a09fee-045b-770b-b745-a62792bb8798"]
            },
            "Event": {
                "type": "object", "additionalProperties": false,
                "properties": { "at": { "type": "integer", "minimum": 0, "maximum": 9 } }
            }
        }
    })
}

fn problems(value: Value) -> String {
    problems_under(&tables(), value)
}

fn problems_under(tables: &Value, value: Value) -> String {
    load::read(&schema(), tables, &[("thread".to_owned(), value)])
        .err()
        .unwrap_or_default()
}

/// Where one is planted and what is put there: nothing takes away what is.
type Change = (String, Value);

/// The base with `changes` in it. Whatever it answers by then is done, or asked
/// by that name, unless a change says otherwise: that is a rule of its own.
fn planted(changes: Vec<Change>) -> Value {
    let mut value = base();
    let says_itself = changes.iter().any(|(path, _)| path.contains("comes_to"));
    for (path, change) in changes {
        let (parent, name) = path.rsplit_once('/').unwrap();
        let parent = value.pointer_mut(parent).unwrap().as_object_mut().unwrap();
        if change.is_null() {
            assert!(parent.remove(name).is_some(), "{path}");
        } else {
            parent.insert(name.to_owned(), change);
        }
    }
    let operations = value.get_mut("operations");
    let operations = operations.and_then(Value::as_object_mut);
    if !says_itself && let Some(operations) = operations {
        for operation in operations.values_mut() {
            let is_recorded = operation["recorded"] != json!(false);
            let answers = operation["answers"].as_object().into_iter().flatten();
            let said: Map<_, _> = answers
                .map(|(name, _)| {
                    let said = if name == "asked" { "asked" } else { "done" };
                    (name.clone(), json!(said))
                })
                .collect();
            let operation = operation.as_object_mut().unwrap();
            operation.remove("comes_to");
            if is_recorded {
                operation.insert("comes_to".to_owned(), said.into());
            }
        }
    }
    value
}

const OP: &str = "/operations/thread.rename";
const STREAM: &str = "/streams/thread.events";

fn op(member: &str, value: Value) -> Change {
    (format!("{OP}/{member}"), value)
}

fn stream(member: &str, value: Value) -> Change {
    (format!("{STREAM}/{member}"), value)
}

fn title(value: Value) -> Change {
    op("args/properties/title", value)
}

/// The operation on the turn plane too, with what its person is asked first.
fn on_turns(turn_card: &str) -> Vec<Change> {
    vec![
        op("planes", json!(["external", "turn"])),
        op("turn_card", json!(turn_card)),
    ]
}

/// The answer that says its person was asked, and on which card.
fn asked() -> Change {
    asked_on(json!({
        "type": "string", "maxLength": 41, "x-rust": "prima::CardId",
        "examples": ["card_01a09fee-045b-770b-b745-a62792bb8798"]
    }))
}

/// The same answer under another name.
fn asked_as(name: &str) -> Change {
    let (_, answer) = asked();
    op(&format!("answers/{name}"), answer)
}

/// The same with a `card` of another type.
fn asked_on(card: Value) -> Change {
    let mut answer = member(&card);
    answer["properties"] = json!({ "card": card });
    answer["required"] = json!(["card"]);
    op("answers/asked", answer)
}

const DESTROYS: &str =
    "what a turn destroys its person allows each time: it needs turn_card: once_only";
const PUBLISHES: &str = "what a turn publishes nobody takes back: it needs turn_card: once_only";
const SHOWS_A_CODE: &str =
    "a person signs for a value that has no x-words: they would be shown its code";
const UNTOLD: &str =
    "a turn whose person is asked is told so: it needs the answer asked, with the card";
const UNASKED: &str = "it answers asked, and turn_card: none asks nobody";
const UNPLACED: &str = "a thread's scope needs an argument that names the thread, \
     and a shared one's a required one";
const UNRECORDED: &str =
    "recorded: false is for a read, and for program.input alone of what does something";
const TYPED_TWICE: &str =
    "program.input would be typed twice if it were asked again: it needs replay: never";
const SHOWN: &str = "a sealed secret is labelled or the resource: either is shown to a person";

/// The one shape of a destination, as the schema has it.
fn destination() -> Value {
    schema()["$defs"]["Destination"]["const"].clone()
}

fn sealed() -> Value {
    json!({ "type": "object", "additionalProperties": false, "x-sealed": true })
}

fn athanor() -> Value {
    json!({
        "type": "string", "maxLength": 40, "x-rust": "prima::AthanorId", "examples": ["ath_01a09fee-045b-770b-b745-a62792bb8798"]
    })
}

fn shared_thread() -> Value {
    json!({
        "type": "string", "maxLength": 40, "x-rust": "prima::SharedThreadId",
        "examples": ["sth_01a09fee-045b-770b-b745-a62792bb8798"]
    })
}

/// A thread of its caller's own, and of no other kind.
fn own_thread_id() -> Value {
    json!({
        "type": "string", "maxLength": 40, "x-rust": "prima::ThreadId",
        "examples": ["thr_01a09fee-045b-770b-b745-a62792bb8798"]
    })
}

/// A thread of either kind.
fn either_thread() -> Value {
    json!({
        "type": "string", "maxLength": 40, "x-rust": "prima::ThreadRef",
        "examples": ["thr_01a09fee-045b-770b-b745-a62792bb8798"]
    })
}

/// Ways a value holds another.
fn member(held: &Value) -> Value {
    json!({ "type": "object", "additionalProperties": false, "properties": { "held": held } })
}

fn list(held: &Value) -> Value {
    json!({ "type": "array", "maxItems": 4, "items": held })
}

fn case(held: &Value) -> Value {
    json!({ "oneOf": [
        {
            "type": "object", "additionalProperties": false, "required": ["plain"],
            "properties": { "plain": { "type": "boolean" } }
        },
        {
            "type": "object", "additionalProperties": false, "required": ["held"],
            "properties": { "held": held }
        }
    ] })
}

/// The one operation under another name, for a rule that is of a name: of
/// the home's scope where its family is the home's own, and of its caller's
/// own otherwise. It admits a chat where a chat's ceiling names it.
fn named(family: &str, owner: &str, name: &str, changes: Vec<Change>) -> String {
    let scope = if authority().administers(name) {
        "home"
    } else {
        "athanor"
    };
    scoped(scope, (family, owner, name), changes)
}

/// The same under `scope`. One that shares has its audience.
fn scoped(scope: &str, names: (&str, &str, &str), mut changes: Vec<Change>) -> String {
    if SHARED_WITH.contains(&names.2) {
        changes.push(op("args/properties/audience", json!({ "type": "boolean" })));
        changes.push(op("args/required", json!(["thread", "audience"])));
    }
    declared(scope, names, changes)
}

/// The one operation under another name and `scope`, with `changes` and
/// nothing more.
fn declared(
    scope: &str,
    (family, owner, name): (&str, &str, &str),
    changes: Vec<Change>,
) -> String {
    let mut value = planted(changes);
    let mut operation = value["operations"]["thread.rename"].take();
    operation["scope"] = json!(scope);
    if authority().is_standings(name) {
        operation["caller"] = json!("any");
    }
    // Under a scope that seats nobody the thread it names is its caller's
    // own, and no other kind.
    let mut thread = value["$defs"]["ThreadRef"].take();
    if !seats(scope) {
        thread["x-rust"] = json!("prima::ThreadId");
    }
    let file = json!({
        "family": family, "owner": owner, "operations": { name: operation },
        "$defs": { "ThreadRef": thread }
    });
    load::read(&schema(), &tables(), &[(family.to_owned(), file)])
        .err()
        .unwrap_or_default()
}

/// What `refused` says of `name`, by its rules.
fn said_of<'r>(refused: &'r str, name: &str) -> Vec<&'r str> {
    let said = format!(": {name}: ");
    let said = refused.lines().filter_map(|line| line.split_once(&said));
    said.map(|(_, why)| why).collect()
}

#[test]
fn the_base_is_not_refused() {
    assert_eq!(problems(base()), "");
}

/// Why, what is changed, and what the refusal says: for a rule of the tables
/// the whole of what it says.
type Planted = (&'static str, Vec<Change>, &'static str);

/// A violation of each rule of an operation.
fn of_operations() -> Vec<Planted> {
    let fresh = json!("credential_entry");
    let any = || op("caller", json!("any"));
    let kernels = || op("kernel_only", json!(true));
    vec![
        (
            "a turn that destroys what it was once allowed",
            [
                on_turns("scoped"),
                vec![op("effect", json!("destructive")), asked()],
            ]
            .concat(),
            DESTROYS,
        ),
        (
            "a turn that destroys and asks nobody",
            [on_turns("none"), vec![op("effect", json!("destructive"))]].concat(),
            DESTROYS,
        ),
        (
            "a turn alone that does",
            vec![
                op("planes", json!(["turn"])),
                op("turn_card", json!("scoped")),
                op("effect", json!("destructive")),
                asked(),
            ],
            DESTROYS,
        ),
        (
            "a turn that is not told its person is asked",
            on_turns("scoped"),
            UNTOLD,
        ),
        ("one that is not, each time", on_turns("once_only"), UNTOLD),
        (
            "an answer that names no card",
            [
                on_turns("scoped"),
                vec![op(
                    "answers/asked",
                    json!({ "type": "object", "additionalProperties": false }),
                )],
            ]
            .concat(),
            UNTOLD,
        ),
        (
            "one whose card may be left out",
            [
                on_turns("scoped"),
                vec![asked(), op("answers/asked/required", json!([]))],
            ]
            .concat(),
            UNTOLD,
        ),
        (
            "one whose card is any text",
            [
                on_turns("scoped"),
                vec![asked_on(json!({ "type": "string", "maxLength": 41 }))],
            ]
            .concat(),
            UNTOLD,
        ),
        (
            "one whose card is another's id",
            [on_turns("scoped"), vec![asked_on(own_thread_id())]].concat(),
            UNTOLD,
        ),
        (
            "a card in an answer of another name",
            [on_turns("once_only"), vec![asked_as("waiting")]].concat(),
            UNTOLD,
        ),
        (
            "an answer nobody is asked for",
            [on_turns("none"), vec![asked()]].concat(),
            UNASKED,
        ),
        (
            "kernel_only on the run plane",
            vec![kernels(), op("planes", json!(["run"]))],
            "kernel_only needs the external plane",
        ),
        (
            "door: http on the run plane",
            vec![op("door", json!("http")), op("planes", json!(["run"]))],
            "door: http needs the external plane: nothing else comes by a door",
        ),
        (
            "a shared thread under the caller's own scope",
            vec![
                op("scope", json!("athanor")),
                op("args/properties/thread", shared_thread()),
            ],
            UNSEATED,
        ),
        (
            "one that may be left out",
            vec![
                op("scope", json!("athanor")),
                op("args/properties/thread", shared_thread()),
                op("args/required", json!([])),
                op("resource", Value::Null),
            ],
            UNSEATED,
        ),
        (
            "one in an object an argument holds",
            vec![
                op("scope", json!("athanor")),
                title(member(&shared_thread())),
            ],
            UNSEATED,
        ),
        (
            "one in a list",
            vec![
                op("scope", json!("none")),
                title(list(&member(&shared_thread()))),
            ],
            UNSEATED,
        ),
        (
            "one in a case",
            vec![op("scope", json!("athanor")), title(case(&shared_thread()))],
            UNSEATED,
        ),
        (
            "a sealed secret from any caller",
            vec![title(sealed()), kernels(), any()],
            "an operation that takes a sealed secret needs caller: person",
        ),
        (
            "one from a chat",
            vec![title(sealed()), kernels(), op("caller", json!("channel"))],
            "an operation that takes a sealed secret needs caller: person",
        ),
        (
            "one from nobody",
            vec![title(sealed()), kernels(), op("caller", json!("anonymous"))],
            "an operation that takes a sealed secret needs caller: person",
        ),
        (
            "one in an object",
            vec![title(member(&sealed())), any()],
            "an operation that takes a sealed secret needs caller: person",
        ),
        (
            "one in a list",
            vec![title(list(&sealed())), any()],
            "an operation that takes a sealed secret needs caller: person",
        ),
        (
            "one in a case",
            vec![title(case(&sealed())), any()],
            "an operation that takes a sealed secret needs caller: person",
        ),
        (
            "one in a case in a list in an object",
            vec![title(member(&list(&case(&sealed())))), any()],
            "an operation that takes a sealed secret needs caller: person",
        ),
        (
            "one by way of a type in a list",
            vec![
                ("/$defs/Kept".into(), sealed()),
                title(list(&json!({ "$ref": "#/$defs/Kept" }))),
                any(),
            ],
            "an operation that takes a sealed secret needs caller: person",
        ),
        (
            "a sealed secret the application may send",
            vec![title(sealed())],
            "an operation that takes a sealed secret needs kernel_only: true",
        ),
        (
            "an answer that says nothing of what came of the call",
            vec![op("comes_to", json!({}))],
            "what is recorded says what came of it: comes_to needs each of its answers and no other",
        ),
        (
            "what an answer that is none comes to",
            vec![op(
                "comes_to",
                json!({ "renamed": "done", "kept": "nothing" }),
            )],
            "what is recorded says what came of it: comes_to needs each of its answers and no other",
        ),
        (
            "an answer that asks nobody and says that it did",
            vec![op("comes_to", json!({ "renamed": "asked" }))],
            "the answer asked comes to asked, and no other does: its person is asked, and nothing done",
        ),
        (
            "what comes of a read that is not recorded",
            vec![
                op("effect", json!("read")),
                op("replay", json!("safe")),
                op("recorded", json!(false)),
                op("comes_to", json!({ "renamed": "done" })),
            ],
            "comes_to is of what is recorded: nothing is kept of any other answer",
        ),
        (
            "a failure that its answer does not say",
            vec![op(
                "comes_to",
                json!({ "renamed": { "done_unless": "failed" } }),
            )],
            "done_unless names a boolean that its answer always has",
        ),
        (
            "a write that gives room",
            vec![op("gives_room", json!(true))],
            "gives_room is for a destructive operation that takes no authority away",
        ),
        (
            "an unrecorded write",
            vec![op("recorded", json!(false)), op("replay", json!("never"))],
            UNRECORDED,
        ),
        (
            "an unrecorded destruction",
            vec![
                op("recorded", json!(false)),
                op("replay", json!("never")),
                op("effect", json!("destructive")),
            ],
            UNRECORDED,
        ),
        (
            "a read that reduces authority",
            vec![
                op("effect", json!("read")),
                op("reduces_authority", json!(true)),
            ],
            "a read reduces no authority",
        ),
        (
            "by_card elsewhere",
            vec![op("reduces_authority", json!("by_card"))],
            "reduces_authority: by_card is system.settle's alone",
        ),
        (
            "by_arguments elsewhere",
            vec![op("reduces_authority", json!("by_arguments"))],
            "reduces_authority: by_arguments is for an operation that is listed as one whose \
             arguments say which way it goes",
        ),
        (
            "a fresh read",
            vec![op("effect", json!("read")), op("fresh", fresh.clone())],
            "a read needs no confirmation",
        ),
        (
            "fresh on the turn plane",
            vec![
                op("planes", json!(["turn"])),
                op("turn_card", json!("none")),
                op("fresh", fresh.clone()),
            ],
            "fresh needs the external plane: nobody else can sign",
        ),
        (
            "signed for, and a turn's without its person asked each time",
            vec![
                op("planes", json!(["external", "turn"])),
                op("turn_card", json!("scoped")),
                op("fresh", fresh.clone()),
            ],
            "what is signed for and open to a turn has its person asked each time: it needs \
             turn_card: once_only",
        ),
        (
            "signed for, and open to a run",
            vec![
                op("planes", json!(["external", "run"])),
                op("fresh", fresh.clone()),
            ],
            "what is signed for is not open to a run: nobody would be asked",
        ),
        (
            "a keyed read",
            vec![op("effect", json!("read"))],
            "a read is asked again as it is: replay: keyed is for what does something",
        ),
        (
            "keyed for nobody",
            vec![op("caller", json!("anonymous"))],
            "replay: keyed needs a caller who is somebody: a key is its caller's own",
        ),
        (
            "nobody's thread",
            vec![op("caller", json!("anonymous"))],
            "caller: anonymous needs scope: none: nobody has no athanor, thread or home",
        ),
        (
            "a thread's scope and no thread",
            vec![op("args/properties/thread", json!({ "type": "boolean" }))],
            UNPLACED,
        ),
        (
            "a shared thread's scope and a thread of the caller's own",
            vec![
                op("scope", json!("shared")),
                ("/$defs/ThreadRef/x-rust".into(), json!("prima::ThreadId")),
            ],
            UNPLACED,
        ),
        (
            "a shared thread's scope and a thread that may be left out",
            vec![op("scope", json!("shared")), op("args/required", json!([]))],
            UNPLACED,
        ),
        (
            "two threads",
            vec![title(json!({ "$ref": "#/$defs/ThreadRef" }))],
            TWO_THREADS,
        ),
        (
            "a second thread in what an argument holds",
            vec![title(member(&shared_thread()))],
            TWO_THREADS,
        ),
        (
            "an athanor",
            vec![title(athanor())],
            "an argument names an athanor: a call reaches its caller's own and no other",
        ),
        (
            "one in a case in a list",
            vec![title(list(&case(&athanor())))],
            "an argument names an athanor: a call reaches its caller's own and no other",
        ),
        (
            "a resource that is no argument",
            vec![op("resource/arg", json!("other"))],
            "resource names no argument",
        ),
        (
            "a resource that is a yes or no",
            vec![
                title(json!({ "type": "boolean" })),
                op("resource/arg", json!("title")),
            ],
            "resource names an argument that is no text",
        ),
        (
            "a resource that holds others",
            vec![
                title(member(&json!({ "type": "boolean" }))),
                op("resource/arg", json!("title")),
            ],
            "resource names an argument that is no text",
        ),
        (
            "a destruction without a resource",
            vec![
                op("effect", json!("destructive")),
                op("resource", Value::Null),
            ],
            "a destructive operation needs a resource whose argument is required",
        ),
        (
            "a destruction of what may be left out",
            vec![
                op("effect", json!("destructive")),
                op("resource", json!({ "arg": "title", "kind": "title" })),
            ],
            "a destructive operation needs a resource whose argument is required",
        ),
        (
            "a label for no argument",
            vec![op("words/labels/other", json!("Other"))],
            "words label an argument there is none of",
        ),
        (
            "a label for no member",
            vec![op("words/labels/title.other", json!("Other"))],
            "words label an argument there is none of",
        ),
        (
            "whether an argument came that there is none of",
            vec![op(
                "words/whether",
                json!({ "titled": { "of": "other", "label": "Whether" } }),
            )],
            "words say whether an argument came that is none, that may not be left out or that \
             has a label, or say it under an argument's name",
        ),
        (
            "whether an argument came that is shown itself",
            vec![op(
                "words/whether",
                json!({ "titled": { "of": "title", "label": "Whether" } }),
            )],
            "words say whether an argument came that is none, that may not be left out or that \
             has a label, or say it under an argument's name",
        ),
        (
            "whether an argument came that always does",
            vec![op(
                "words/whether",
                json!({ "threaded": { "of": "thread", "label": "Whether" } }),
            )],
            "words say whether an argument came that is none, that may not be left out or that \
             has a label, or say it under an argument's name",
        ),
        (
            "whether an argument came, under an argument's name",
            vec![
                op("words/labels", json!({})),
                op(
                    "words/whether",
                    json!({ "title": { "of": "title", "label": "Whether" } }),
                ),
            ],
            "words say whether an argument came that is none, that may not be left out or that \
             has a label, or say it under an argument's name",
        ),
        (
            "a label for a member alone",
            vec![
                op("args/properties/event", json!({ "$ref": "#/$defs/Event" })),
                op("words/labels/event.at", json!("When")),
            ],
            "words label a member of an argument that has no label",
        ),
        (
            "message content names arguments that are not there",
            vec![op(
                "message_content",
                json!({ "words": "body", "attachments": "attachments", "blank_ranges": [[0, 32]] }),
            )],
            "message_content needs required plain text, an optional list, and ordered scalar ranges",
        ),
        (
            "a sealed secret with a label",
            vec![kernels(), title(sealed())],
            SHOWN,
        ),
        (
            "a label for what holds one",
            vec![kernels(), title(list(&member(&sealed())))],
            SHOWN,
        ),
        // All the arguments are one sealed secret: whatever is shown of them
        // is a piece of it.
        (
            "a label for a piece of one",
            vec![
                kernels(),
                op("args/x-sealed", json!(true)),
                op("resource", Value::Null),
            ],
            SHOWN,
        ),
        (
            "a resource that is a piece of one",
            vec![
                kernels(),
                op("args/x-sealed", json!(true)),
                op("words/labels", Value::Null),
            ],
            SHOWN,
        ),
        (
            "arguments that are a destination",
            vec![op("args", destination())],
            "its arguments are a type of Prima's: they are its own",
        ),
        (
            "a secret that is read back",
            vec![op("answers/renamed", member(&sealed()))],
            "an answer holds a sealed secret: nobody reads one back",
        ),
        (
            "an accepted case that is none",
            vec![op(
                "cases",
                json!([{ "why": "no thread", "args": {}, "expect": "accepted" }]),
            )],
            "a case is accepted, and its schema refuses it",
        ),
    ]
}

/// A violation of each rule of a stream.
fn of_streams() -> Vec<Planted> {
    let place = "subject/properties/title";
    vec![
        (
            "kernel_only on the turn plane",
            vec![
                stream("kernel_only", json!(true)),
                stream("planes", json!(["turn"])),
            ],
            "kernel_only needs the external plane",
        ),
        (
            "nobody's thread",
            vec![stream("caller", json!("anonymous"))],
            "caller: anonymous needs scope: none: nobody has no athanor, thread or home",
        ),
        (
            "a thread's scope and no thread",
            vec![stream(
                "subject/properties/thread",
                json!({ "type": "boolean" }),
            )],
            UNPLACED,
        ),
        (
            "two threads",
            vec![stream(place, json!({ "$ref": "#/$defs/ThreadRef" }))],
            TWO_THREADS,
        ),
        (
            "a second thread in what its subject holds",
            vec![stream(place, case(&shared_thread()))],
            TWO_THREADS,
        ),
        (
            "a shared thread under the caller's own scope",
            vec![
                stream("scope", json!("athanor")),
                stream("subject/properties/thread", shared_thread()),
            ],
            UNSEATED,
        ),
        (
            "one that may be left out",
            vec![
                stream("scope", json!("athanor")),
                stream("subject/properties/thread", shared_thread()),
                stream("subject/required", json!([])),
            ],
            UNSEATED,
        ),
        (
            "one in an object its subject holds",
            vec![
                stream("scope", json!("athanor")),
                stream(place, member(&shared_thread())),
            ],
            UNSEATED,
        ),
        (
            "one in a list",
            vec![
                stream("scope", json!("athanor")),
                stream(place, list(&member(&shared_thread()))),
            ],
            UNSEATED,
        ),
        (
            "one in a case",
            vec![
                stream("scope", json!("athanor")),
                stream(place, case(&shared_thread())),
            ],
            UNSEATED,
        ),
        (
            "an athanor",
            vec![stream(place, member(&athanor()))],
            "an argument names an athanor: a call reaches its caller's own and no other",
        ),
        (
            "a subject that is a destination",
            vec![stream("subject", destination())],
            "its subject is a type of Prima's: it is its own",
        ),
        (
            "a sealed secret in what it is asked with",
            vec![stream(place, list(&sealed()))],
            "a stream holds a sealed secret",
        ),
        (
            "one in what it says",
            vec![("/$defs/Event/properties/at".into(), sealed())],
            "a stream holds a sealed secret",
        ),
        (
            "pieces that are kept",
            vec![stream("kind", json!("delta"))],
            "only a journal keeps items to replay",
        ),
        (
            "bytes that are kept",
            vec![stream("kind", json!("bytes"))],
            "only a journal keeps items to replay",
        ),
        (
            "an accepted case that is none",
            vec![stream(
                "cases",
                json!([{ "why": "a number", "args": { "thread": 1 }, "expect": "accepted" }]),
            )],
            "a case is accepted, and its schema refuses it",
        ),
    ]
}

#[test]
fn what_contradicts_itself_is_refused() {
    let of = |planted: Vec<Planted>, name: &'static str| {
        planted
            .into_iter()
            .map(move |(why, changes, said)| (why, changes, format!("thread.yaml: {name}: {said}")))
    };
    let all = of(of_operations(), "thread.rename").chain(of(of_streams(), "thread.events"));
    for (why, changes, said) in all {
        let problems = problems(planted(changes));
        assert!(problems.lines().any(|it| it == said), "{why}: {problems}");
    }
}

/// What may be a shared thread is looked at under a scope that seats its
/// caller, and under no other: of either type that may name one, wherever it
/// is held, and whether or not a call must give it.
#[test]
fn a_shared_thread_is_named_where_its_caller_is_seated() {
    let holds: [fn(&Value) -> Value; 3] = [member, list, case];
    for scope in ["shared", "thread"] {
        let by_an_operation = vec![
            op("scope", json!(scope)),
            op("args/properties/thread", shared_thread()),
        ];
        let by_a_stream = vec![
            stream("scope", json!(scope)),
            stream("subject/properties/thread", shared_thread()),
        ];
        for named in [by_an_operation, by_a_stream] {
            assert_eq!(problems(planted(named)), "", "{scope}");
        }
    }
    for scope in ["athanor", "home", "none"] {
        for thread in [shared_thread(), either_thread()] {
            // The one it names itself, and one beside its own.
            let mut held = vec![thread.clone()];
            held.extend(holds.map(|held| held(&thread)));
            for held in held {
                let refused = scoped(
                    scope,
                    ("thread", "aqua", "thread.rename"),
                    vec![title(held.clone())],
                );
                let said = said_of(&refused, "thread.rename");
                assert!(said.contains(&UNSEATED), "{scope} {held}: {refused}");
            }
            let of_a_stream = vec![
                stream("scope", json!(scope)),
                stream("subject/properties/thread", thread),
            ];
            let refused = problems(planted(of_a_stream));
            let said = said_of(&refused, "thread.events");
            assert!(said.contains(&UNSEATED), "{scope}: {refused}");
        }
    }
    // Its caller's own thread is named under any of them.
    let own = scoped("athanor", ("thread", "aqua", "thread.rename"), vec![]);
    assert_eq!(own, "");
}

/// A call reaches one thread. A second is refused wherever it is held, under
/// the scopes that seat its caller too: nobody looks at more than the one a
/// call is of.
#[test]
fn a_second_thread_is_refused_wherever_it_is_held() {
    let holds: [fn(&Value) -> Value; 3] = [member, list, case];
    let deep = |held: &Value| member(&list(&case(held)));
    let either = json!({ "$ref": "#/$defs/ThreadRef" });
    let own = json!({
        "type": "string", "maxLength": 40, "x-rust": "prima::ThreadId",
        "examples": ["thr_01a09fee-045b-770b-b745-a62792bb8798"]
    });
    for thread in [shared_thread(), either, own] {
        let mut second = vec![thread.clone(), deep(&thread)];
        second.extend(holds.map(|held| held(&thread)));
        for held in second {
            let of_an_operation = problems(planted(vec![title(held.clone())]));
            assert_eq!(
                said_of(&of_an_operation, "thread.rename"),
                [TWO_THREADS],
                "{held}"
            );
            let place = "subject/properties/title";
            let of_a_stream = problems(planted(vec![stream(place, held.clone())]));
            assert_eq!(
                said_of(&of_a_stream, "thread.events"),
                [TWO_THREADS],
                "{held}"
            );
        }
    }
    // One thread that a case names, and no other: a value is one case.
    let one_of = json!({ "oneOf": [
        {
            "type": "object", "additionalProperties": false, "required": ["own"],
            "properties": { "own": { "$ref": "#/$defs/ThreadRef" } }
        },
        {
            "type": "object", "additionalProperties": false, "required": ["shared"],
            "properties": { "shared": shared_thread() }
        }
    ] });
    let cases = vec![
        op("args/properties/thread", Value::Null),
        op("args/required", json!([])),
        op("resource", Value::Null),
        title(one_of),
    ];
    let refused = problems(planted(cases));
    assert!(!said_of(&refused, "thread.rename").contains(&TWO_THREADS));
}

/// The operations that share name an audience in the argument of that name,
/// and nowhere else: a shared thread there is under the caller's own scope,
/// and one in any other argument of theirs is refused as anybody's is. Each
/// has the argument, and requires it.
#[test]
fn an_audience_is_named_by_the_argument_of_that_name_alone() {
    let holds: [fn(&Value) -> Value; 3] = [member, list, case];
    let no_audience =
        "it says whom something is shared with: it needs the argument audience, and requires it";
    let audience = |held: Value| op("args/properties/audience", held);
    let required = || op("args/required", json!(["thread", "audience"]));
    let says = |name: &str, changes: Vec<Change>| -> Vec<String> {
        let refused = declared("athanor", ("share", "sanctum", name), changes);
        let said = said_of(&refused, name);
        said.into_iter().map(str::to_owned).collect()
    };
    let unseated = |said: &[String]| said.iter().any(|said| said == UNSEATED);
    let two = |said: &[String]| said.iter().any(|said| said == TWO_THREADS);
    let unnamed = |said: &[String]| said.iter().any(|said| said == no_audience);
    for name in SHARED_WITH {
        for held in holds {
            let said = says(name, vec![audience(held(&shared_thread())), required()]);
            assert!(
                !unseated(&said) && !two(&said) && !unnamed(&said),
                "{said:?}"
            );
            // The same in an argument of another name, with the audience or
            // without it.
            let extra = op("args/properties/extra", held(&shared_thread()));
            let beside = vec![audience(case(&shared_thread())), required(), extra.clone()];
            let said = says(name, beside);
            assert!(unseated(&said) && !unnamed(&said), "{name}: {said:?}");
            let said = says(name, vec![extra]);
            assert!(unseated(&said) && unnamed(&said), "{name}: {said:?}");
        }
        // The thread the call itself is of is no audience.
        let of = vec![
            audience(case(&shared_thread())),
            required(),
            title(shared_thread()),
        ];
        assert!(unseated(&says(name, of)), "{name}");
        // An audience that may be left out is none it can be held to.
        let said = says(name, vec![audience(case(&shared_thread()))]);
        assert!(unnamed(&said) && !unseated(&said), "{name}: {said:?}");
        assert!(unnamed(&says(name, vec![])), "{name}");
    }
    // Nobody else's argument of that name is one.
    let another = vec![audience(case(&shared_thread())), required()];
    let said = says("share.revoke", another);
    assert!(unseated(&said) && !unnamed(&said), "{said:?}");
}

/// The operations that name an audience are those of the catalog that hold
/// what may be a shared thread under the caller's own scope, and they hold
/// it in their audience alone: no name is listed for what it does not do,
/// and no stream is among them.
#[test]
fn the_operations_that_name_an_audience_are_the_catalogs() {
    let families = load::catalog(&load::root().unwrap()).unwrap();
    let mut audiences = Vec::new();
    for family in &families {
        for op in &family.operations {
            if !seats(&op.scope) && sits(family, &op.args, None) {
                assert!(!sits(family, &op.args, Some(AUDIENCE)), "{}", op.name);
                audiences.push(op.name.as_str());
            }
        }
        for stream in &family.streams {
            let seated = seats(&stream.scope) || !sits(family, &stream.subject, None);
            assert!(seated, "{}", stream.name);
        }
    }
    assert_eq!(audiences, SHARED_WITH);
}

/// An athanor's id is one without its type too: by what it is called, however
/// it is held, and by what its own example is. An operation and a stream are
/// held to it alike.
#[test]
fn a_text_that_is_an_athanors_id_is_refused_whatever_its_type() {
    let named = "an argument names an athanor: a call reaches its caller's own and no other";
    let mut id = athanor();
    id.as_object_mut().unwrap().remove("x-rust");
    let mut bare = id.clone();
    bare.as_object_mut().unwrap().remove("examples");
    let nested = json!({
        "type": "object", "additionalProperties": false, "required": ["id"],
        "properties": { "id": bare }
    });
    for (name, kind) in [
        ("athanor", &bare),
        ("athanor_id", &bare),
        ("athanor_id", &id),
        ("target_athanor", &bare),
        ("target_athanor_id", &bare),
        ("athanors", &list(&bare)),
        ("athanor_ids", &list(&bare)),
        ("athanor", &nested),
        ("athanor", &list(&nested)),
        (
            "to",
            &json!({
                "type": "object", "additionalProperties": false, "properties": { "athanor": bare }
            }),
        ),
        // It is called something else, and says itself what it is.
        ("whose", &id),
        ("whose", &list(&case(&id))),
    ] {
        let place = format!("properties/{name}");
        let refused = problems(planted(vec![op(&format!("args/{place}"), kind.clone())]));
        assert_eq!(
            said_of(&refused, "thread.rename"),
            [named],
            "{name}: {kind}"
        );
        let refused = problems(planted(vec![stream(
            &format!("subject/{place}"),
            kind.clone(),
        )]));
        assert_eq!(
            said_of(&refused, "thread.events"),
            [named],
            "{name}: {kind}"
        );
    }
}

/// The rules that are of an operation's name, on the operation that has it.
#[test]
fn what_the_kernel_alone_sends_is_declared_so() {
    let kernels = "the kernel alone sends this: it needs kernel_only: true";
    for (family, name) in [
        ("channel", "channel.create"),
        ("channel", "channel.pair"),
        ("pairing", "pairing.create"),
        ("pairing", "pairing.pair"),
        ("invitation", "invitation.create"),
        ("pairing", "pairing.refuse"),
        ("session", "session.end"),
        ("session", "session.lock"),
        ("session", "session.revoke"),
        ("session", "session.revoke_others"),
        ("session", "session.unlock"),
        ("share", "share.audience"),
        ("share", "share.create"),
        ("system", "system.answers"),
        ("system", "system.card"),
        ("system", "system.forget"),
        ("system", "system.settle"),
        ("vault", "vault.authorize"),
        ("vault", "vault.intake"),
        ("vault", "vault.put"),
    ] {
        let mut declared = vec![op("replay", json!("never"))];
        declared.extend(authority().row_of(name).map(|row| op("fresh", json!(row))));
        if name == "system.settle" {
            declared.push(op("reduces_authority", json!("by_card")));
        }
        let refused = named(family, "sanctum", name, declared.clone());
        assert_eq!(said_of(&refused, name), [kernels], "{name}");
        declared.push(op("kernel_only", json!(true)));
        assert_eq!(named(family, "sanctum", name, declared), "", "{name}");
    }
    // One of another verb lets nobody in and is anyone's to ask, and one
    // that is signed for is the kernel's where its row says so.
    assert_eq!(named("channel", "sanctum", "channel.rename", vec![]), "");
    assert_eq!(named("channel", "sanctum", "channel.revoke", vec![]), "");
    let issued = vec![op("fresh", json!("credential_issuance"))];
    assert_eq!(named("webhook", "opus", "webhook.create", issued), "");
    // What the tables do not keep to it is not declared to be the kernel's:
    // one of no list, one of another verb of a family that lets people in, and
    // one that is signed for and is anyone's to send.
    let others = "kernel_only: true, and contracts/authority.json has others send this too";
    for (family, owner, name) in [
        ("system", "sanctum", "system.peek"),
        ("channel", "sanctum", "channel.rename"),
        ("webhook", "opus", "webhook.create"),
    ] {
        let mut declared = vec![op("kernel_only", json!(true))];
        declared.extend(authority().row_of(name).map(|row| op("fresh", json!(row))));
        let refused = named(family, owner, name, declared);
        assert_eq!(said_of(&refused, name), [others], "{name}");
    }
}

/// Every change of SECURITY.md §6.2 that has an operation's name is signed
/// for under its own row: it has no other, and is not without one.
#[test]
fn what_is_signed_for_names_its_row() {
    let unsigned = "this is signed for: fresh needs its row of the confirmation table";
    let rows = schema()["$defs"]["Fresh"]["enum"]
        .as_array()
        .unwrap()
        .clone();
    let signed = [
        ("athanor", "sanctum", "athanor.erase", "disk_removal"),
        ("channel", "sanctum", "channel.create", "channel_pairing"),
        ("channel", "sanctum", "channel.pair", "channel_pairing"),
        ("door", "sanctum", "door.promote", "platform_admin_marking"),
        ("entry", "compendium", "entry.publish", "publication"),
        ("pairing", "sanctum", "pairing.remove", "pairing_revocation"),
        ("program", "opus", "program.create", "program_definition"),
        ("program", "opus", "program.update", "program_definition"),
        ("registry", "compendium", "registry.add", "registry_choice"),
        (
            "registry",
            "compendium",
            "registry.offer",
            "registry_choice",
        ),
        ("share", "sanctum", "share.audience", "credential_sharing"),
        ("share", "sanctum", "share.create", "credential_sharing"),
        ("session", "sanctum", "session.revoke", "session_revocation"),
        (
            "session",
            "sanctum",
            "session.revoke_others",
            "session_revocation",
        ),
        ("system", "sanctum", "system.broaden", "question_always_any"),
        ("system", "sanctum", "system.reenable", "restore_reenable"),
        (
            "toolserver",
            "opus",
            "toolserver.create",
            "program_definition",
        ),
        (
            "toolserver",
            "opus",
            "toolserver.update",
            "program_definition",
        ),
        ("vault", "sanctum", "vault.authorize", "credential_entry"),
        ("vault", "sanctum", "vault.put", "credential_entry"),
        ("webhook", "opus", "webhook.create", "credential_issuance"),
    ];
    for (family, owner, name, row) in signed {
        let tables = authority();
        let kernels = tables.signed().find(|(_, it)| it.name == name);
        let kernels = kernels.unwrap().1.kernel_only;
        let with = |fresh: Option<&Value>| {
            let kernels = op("kernel_only", json!(kernels));
            let mut changes = vec![op("replay", json!("never")), kernels];
            changes.extend(fresh.map(|row| op("fresh", row.clone())));
            named(family, owner, name, changes)
        };
        assert_eq!(said_of(&with(None), name), [unsigned], "{name}");
        for other in &rows {
            let said = with(Some(other));
            let expected = if other == row { vec![] } else { vec![unsigned] };
            assert_eq!(said_of(&said, name), expected, "{name} under {other}");
            assert_eq!(said.is_empty(), other == row, "{said}");
        }
    }
    assert_eq!(authority().signed().count(), signed.len());
}

const EACH_TIME_OF_SOME: &str = "it is asked each time of a kind of entry, and may be allowed for \
    good of the others: it needs turn_card: scoped";

/// What the tables have asked about each time of a scroll is one that a turn's
/// person is asked about at all, and may allow for good of anything else.
#[test]
fn what_is_asked_each_time_of_a_scroll_is_asked_of_every_entry() {
    let activates = |turn_card: &str| {
        let mut changes = on_turns(turn_card);
        if turn_card != "none" {
            changes.push(asked());
        }
        let refused = named("entry", "compendium", "entry.activate", changes);
        let said = said_of(&refused, "entry.activate").into_iter();
        said.map(str::to_owned).collect::<Vec<_>>()
    };
    assert_eq!(activates("scoped"), [] as [&str; 0]);
    for turn_card in ["none", "once_only"] {
        assert_eq!(activates(turn_card), [EACH_TIME_OF_SOME], "{turn_card}");
    }
}

/// A row on an operation the tables sign for under none is refused: its card
/// would say what the change is not.
/// Whoever signs for one of a few values reads what it is, also where it is held
/// by something else or in a list. What is shown to nobody needs no words.
#[test]
fn a_value_that_is_signed_for_has_words() {
    let tables = signing("thread.rename", "credential_entry");
    let code = json!({ "type": "string", "enum": ["a_b", "c"] });
    let mut worded = code.clone();
    worded["x-words"] = json!({ "a_b": "One of them", "c": "The other" });
    let signed = |kind: Value| {
        let changes = vec![op("fresh", json!("credential_entry")), title(kind)];
        problems_under(&tables, planted(changes))
    };
    let held = |kind: &Value| {
        json!({
            "type": "object", "additionalProperties": false, "properties": { "way": kind }
        })
    };
    let listed = |kind: &Value| json!({ "type": "array", "maxItems": 2, "items": held(kind) });
    for kind in [code.clone(), held(&code), listed(&code)] {
        assert_eq!(said_of(&signed(kind), "thread.rename"), [SHOWS_A_CODE]);
    }
    for kind in [worded.clone(), held(&worded), listed(&worded)] {
        assert_eq!(signed(kind), "");
    }
    let unshown = vec![
        op("fresh", json!("credential_entry")),
        op("words/labels", Value::Null),
        title(code.clone()),
    ];
    assert_eq!(problems_under(&tables, planted(unshown)), "");
    assert_eq!(problems(planted(vec![title(code)])), "");
}

#[test]
fn what_the_tables_do_not_sign_for_has_no_row() {
    let unlisted = "fresh names a row, and contracts/authority.json signs this for under none";
    let renewed = vec![op("fresh", json!("credential_issuance"))];
    let refused = named("channel", "sanctum", "channel.rename", renewed);
    assert_eq!(said_of(&refused, "channel.rename"), [unlisted]);
    let signed = vec![op("fresh", json!("credential_entry"))];
    let refused = problems(planted(signed.clone()));
    assert_eq!(said_of(&refused, "thread.rename"), [unlisted]);
    let tables = signing("thread.rename", "credential_entry");
    assert_eq!(problems_under(&tables, planted(signed)), "");
    // Under another row than the tables' own it is refused as before.
    let tables = signing("thread.rename", "disk_removal");
    let other = vec![op("fresh", json!("credential_entry"))];
    let refused = problems_under(&tables, planted(other));
    assert_eq!(
        said_of(&refused, "thread.rename"),
        ["this is signed for: fresh needs its row of the confirmation table"]
    );
}

/// The tables say nothing twice, and name nothing another of them lacks.
#[test]
fn tables_that_contradict_themselves_are_refused() {
    let rows = schema()["$defs"]["Fresh"]["enum"].clone();
    let rows: Vec<&str> = rows
        .as_array()
        .unwrap()
        .iter()
        .filter_map(Value::as_str)
        .collect();
    let rows = rows.as_slice();
    let refused = |change: &dyn Fn(&mut Value)| -> Vec<String> {
        let mut tables = tables();
        change(&mut tables);
        super::authority(&Authority::read(&tables).unwrap(), rows)
    };
    assert_eq!(refused(&|_| {}), [] as [String; 0]);
    let said = |change: &dyn Fn(&mut Value), why: &str| {
        let refused = refused(change);
        let expected = format!("contracts/authority.json: {why}");
        assert_eq!(refused, [expected], "{why}");
    };
    let again = |table: &'static str| {
        move |tables: &mut Value| {
            let rows = tables[table].as_array_mut().unwrap();
            rows.push(rows[0].clone());
        }
    };
    said(&again("callers"), "the caller anonymous is named twice");
    said(&again("scopes"), "the scope athanor is named twice");
    said(&again("ceilings"), "the standing channel is named twice");
    said(&again("lines"), "the line aloud is named twice");
    said(
        &again("settlements"),
        "the settlement of line from kernel with deny is named twice",
    );
    let unceilinged = |tables: &mut Value| {
        tables["ceilings"].as_array_mut().unwrap().remove(0);
    };
    said(&unceilinged, "the caller channel has no ceiling");
    let unsurfaced = |tables: &mut Value| {
        tables["surfaces"] = json!(["kernel"]);
        let settlements = tables["settlements"].as_array_mut().unwrap();
        settlements.retain(|it| it["surface"] != "channel");
    };
    said(&unsurfaced, "the caller channel answers from no surface");
    let uncarded = |card: &'static str| {
        move |tables: &mut Value| {
            for table in ["cards", "settlements"] {
                let rows = tables[table].as_array_mut().unwrap();
                rows.retain(|it| it["card"] != card);
            }
        }
    };
    said(&uncarded("ask"), "the line ask is asked on no card");
    // What is asked each time has the card of it, though no line is always
    // asked so: a version that nobody chose asks any of them each time. And no
    // surface allows that card for good.
    let nothing_once = |tables: &mut Value| {
        uncarded("line_once")(tables);
        for line in tables["lines"].as_array_mut().unwrap() {
            line["once_only"] = json!([]);
        }
    };
    for uncarded_once in [&uncarded("line_once") as &dyn Fn(&mut Value), &nothing_once] {
        said(
            uncarded_once,
            "what is allowed once at a time is asked on no card",
        );
    }
    for surface in ["kernel", "channel"] {
        let for_good = |tables: &mut Value| {
            let settlements = tables["settlements"].as_array_mut().unwrap();
            settlements.push(json!({
                "card": "line_once", "surface": surface, "verdict": "allow_always",
                "when": null, "depleted": "never"
            }));
        };
        said(
            &for_good,
            &format!("line_once is allowed for good from {surface}, and it is asked each time"),
        );
    }
    said(
        &|tables| {
            tables["verdicts"]
                .as_array_mut()
                .unwrap()
                .retain(|it| it != "dismiss")
        },
        "the settlement of news from kernel with dismiss names what no table has",
    );
    said(
        &|tables| tables["fresh"].as_array_mut().unwrap().swap(0, 1),
        "fresh is not the confirmation table, row for row and in its order",
    );
    let signed_twice = |tables: &mut Value| {
        let signed = tables["fresh"][0]["operations"][0].clone();
        tables["fresh"][1]["operations"]
            .as_array_mut()
            .unwrap()
            .push(signed);
    };
    said(
        &signed_twice,
        "the signed operation channel.create is named twice",
    );
    said(
        &|tables| tables["kernel_only"]["operations"] = json!(["vault.put"]),
        "vault.put is signed for, and its row says whose it is",
    );
    said(
        &|tables| tables["machines"]["share"]["moves"][0]["to"] = json!("gone"),
        "a move of a share is between states it has none of",
    );
    let moved_twice = |tables: &mut Value| {
        let moves = tables["machines"]["card"]["moves"].as_array_mut().unwrap();
        moves.push(json!({ "from": "open", "on": "settle", "to": "left" }));
    };
    said(
        &moved_twice,
        "the move of a card from open on settle is named twice",
    );
    // What the schema refuses never reaches these: a row that is no row, a
    // table that is left out, a member nobody reads, a standing that may do
    // anything, and a line that does not say what of it is allowed once.
    for change in [
        (|tables| tables["fresh"][0]["row"] = json!("anything")) as fn(&mut Value),
        |tables| tables["settlements"][0]["depleted"] = json!("sometimes"),
        |tables| drop(tables.as_object_mut().unwrap().remove("ceilings")),
        |tables| tables["callers"][0]["trusted"] = json!(true),
        |tables| tables["ceilings"][0]["operations"] = json!("any"),
        |tables| tables["lines"][0]["once_only"] = json!("always"),
        |tables| tables["lines"][0]["once_only"] = json!("turn_card"),
        |tables| {
            let of = json!([{ "operation": "entry.activate", "kind": "x" }]);
            tables["lines"][0]["once_only"] = json!({ "declared": "turn_card", "entries": of });
        },
        |tables| {
            let of = json!([{ "operation": "entry.activate", "elsewhere": "sometimes" }]);
            tables["lines"][0]["once_only"] = json!({ "declared": "turn_card", "entries": of });
        },
        |tables| {
            let line = tables["lines"][0].as_object_mut().unwrap();
            assert!(line.remove("once_only").is_some());
        },
    ] {
        let mut tables = tables();
        change(&mut tables);
        assert!(load::authority(&schema(), &tables).is_err());
    }
}

#[test]
fn what_a_home_says_once_is_never_asked_again() {
    let once = "its answer holds a secret that is said once: it needs replay: never";
    for (family, name) in [
        ("channel", "channel.create"),
        ("channel", "channel.pair"),
        ("invitation", "invitation.create"),
    ] {
        for replay in ["keyed", "safe"] {
            let mut said = vec![op("kernel_only", json!(true)), op("replay", json!(replay))];
            said.extend(authority().row_of(name).map(|row| op("fresh", json!(row))));
            let refused = named(family, "sanctum", name, said);
            assert_eq!(said_of(&refused, name), [once], "{name} {replay}");
        }
    }
}

/// What is typed into a program's terminal is the one thing that is done and
/// not recorded, and nothing else that is asked of a program is.
#[test]
fn what_is_typed_into_a_program_alone_is_done_and_not_recorded() {
    let typed = |name: &str, replay: &str| {
        let unrecorded = vec![
            op("effect", json!("execute")),
            op("recorded", json!(false)),
            op("replay", json!(replay)),
        ];
        let refused = named("program", "opus", name, unrecorded);
        said_of(&refused, name).join("; ")
    };
    assert_eq!(typed("program.input", "never"), "");
    for replay in ["keyed", "safe"] {
        assert_eq!(typed("program.input", replay), TYPED_TWICE, "{replay}");
    }
    for other in ["program.session", "program.type", "program.inputs"] {
        assert_eq!(typed(other, "never"), UNRECORDED, "{other}");
    }
}

/// There is no way to give a type two others at once, so a secret in one is
/// in no type at all: what a contract may be written in is closed.
#[test]
fn a_type_is_never_several_at_once() {
    let plain = json!({ "type": "boolean" });
    let kernels = || op("kernel_only", json!(true));
    for keyword in ["anyOf", "allOf", "not", "if"] {
        let of = |held: &Value| match keyword {
            "anyOf" | "allOf" => json!({ keyword: [held, held] }),
            _ => json!({ keyword: held }),
        };
        for held in [&plain, &sealed()] {
            let beside = |mut kind: Value| {
                kind[keyword] = of(held)[keyword].clone();
                kind
            };
            for (place, kind) in [
                ("in place", of(held)),
                ("in a list", list(&of(held))),
                ("in a member", member(&of(held))),
                ("in a case", case(&of(held))),
                (
                    "beside a text",
                    beside(json!({ "type": "string", "maxLength": 9 })),
                ),
                ("beside members", beside(member(&plain))),
            ] {
                let refused = problems(planted(vec![kernels(), title(kind)]));
                let at = "thread.yaml at /operations/thread.rename/args/properties/title";
                assert!(refused.contains(at), "{keyword} {place}: {refused}");
            }
            let refused = problems(planted(vec![op(
                &format!("args/{keyword}"),
                of(held)[keyword].clone(),
            )]));
            assert!(refused.contains("was unexpected"), "{keyword}: {refused}");
        }
    }
    // Every way there is to hold one is walked.
    let any = || op("caller", json!("any"));
    for held in [
        sealed(),
        member(&sealed()),
        list(&sealed()),
        case(&sealed()),
    ] {
        let refused = problems(planted(vec![title(held.clone()), any()]));
        assert!(
            refused.contains("needs caller: person"),
            "{held}: {refused}"
        );
    }
    let refused = problems(planted(vec![op("args/x-sealed", json!(true)), any()]));
    assert!(refused.contains("needs caller: person"), "{refused}");
}

/// Prima's own object is written to the letter wherever it is named, so what
/// Rust reads is what everyone else is told.
#[test]
fn a_type_of_primas_has_one_shape() {
    let whole = destination();
    assert_eq!(problems(planted(vec![title(whole.clone())])), "");
    let mut narrower = whole.clone();
    narrower["properties"]["methods"]["items"]["enum"] = json!(["GET"]);
    let mut wider = whole.clone();
    wider["properties"]["user"] = json!({ "type": "boolean" });
    let empty = json!({
        "type": "object", "additionalProperties": false, "x-rust": "prima::dest::Destination"
    });
    for other in [empty, narrower, wider] {
        let place = "/operations/thread.rename/args/properties/title";
        let refused = problems(planted(vec![title(other.clone())]));
        assert!(
            refused.contains(&format!("thread.yaml at {place}: ")),
            "{refused}"
        );
        let refused = problems(planted(vec![
            title(json!({ "$ref": "#/$defs/Where" })),
            ("/$defs/Where".into(), other),
        ]));
        assert!(
            refused.contains("thread.yaml at /$defs/Where: "),
            "{refused}"
        );
    }
}

#[test]
fn the_kernel_alone_reads_the_cards() {
    let mut cards = base();
    let mut events = cards["streams"]["thread.events"].take();
    events["scope"] = json!("athanor");
    events["subject"]["properties"]["thread"] = own_thread_id();
    let mut file = json!({
        "family": "system", "owner": "sanctum", "streams": { "system.cards": events },
        "$defs": { "Event": cards["$defs"]["Event"] }
    });
    let read =
        |file: &Value| load::read(&schema(), &tables(), &[("system".to_owned(), file.clone())]);
    let refused = read(&file).err().unwrap_or_default();
    let said = "system.cards: the kernel alone reads this: it needs kernel_only: true";
    assert!(refused.contains(said), "{refused}");
    file["streams"]["system.cards"]["kernel_only"] = json!(true);
    assert!(read(&file).is_ok());
    // And nothing the tables do not say it reads alone.
    file["streams"]["system.others"] = file["streams"]["system.cards"].take();
    file["streams"]
        .as_object_mut()
        .unwrap()
        .remove("system.cards");
    let refused = read(&file).err().unwrap_or_default();
    let said = "system.others: kernel_only: true, and contracts/authority.json has others read \
                this too";
    assert!(refused.contains(said), "{refused}");
}

/// What may be: each is a pair the tables could be thought to refuse.
#[test]
fn what_does_not_contradict_itself_is_not_refused() {
    // A chat may deny a card that the application may not answer.
    let settles = vec![
        op("kernel_only", json!(true)),
        op("reduces_authority", json!("by_card")),
    ];
    assert_eq!(named("system", "sanctum", "system.settle", settles), "");
    // Under no scope the thread it names is of one kind, its caller's own.
    let nobodys = vec![
        op("caller", json!("anonymous")),
        op("scope", json!("none")),
        op("replay", json!("safe")),
        op("args/properties/thread", own_thread_id()),
    ];
    let of_a_turn = vec![
        op("planes", json!(["turn"])),
        op("turn_card", json!("none")),
        op("kernel_only", Value::Null),
    ];
    // A turn's person is asked for what they may allow for good, and each
    // time for what it destroys; and what no turn does may ask somebody else.
    let asks_first = [on_turns("scoped"), vec![asked()]].concat();
    let asks_each_time = [
        on_turns("once_only"),
        vec![op("effect", json!("destructive")), asked()],
    ]
    .concat();
    let asks_from_a_run = vec![op("planes", json!(["external", "run"])), asked()];
    let a_read = vec![
        op("effect", json!("read")),
        op("replay", json!("safe")),
        op("recorded", json!(false)),
    ];
    let signed_for = vec![op("fresh", json!("credential_sharing"))];
    // The schema has no word for what its reader holds a text to.
    let by_hand = json!([
        { "why": "a title of one sign", "args": { "thread": "thr_01a09fee-045b-770b-b745-a62792bb8798", "title": "!" }, "expect": "refused" },
        { "why": "no title", "args": { "thread": "thr_01a09fee-045b-770b-b745-a62792bb8798" }, "expect": "accepted" }
    ]);
    // A card may show no resource, and nothing beside the operation.
    let signed_for_bare = vec![
        op("fresh", json!("restore_reenable")),
        op("resource", Value::Null),
        op("words/labels", Value::Null),
    ];
    // A card calls what an argument holds what its catalog does, by its path.
    let named_within = vec![
        op("args/properties/event", json!({ "$ref": "#/$defs/Event" })),
        op("words/labels/event", json!("Event")),
        op("words/labels/event.at", json!("When")),
    ];
    // What is only called an athanor names none, and a refusal's word may be
    // what somebody answered.
    let called_one = vec![
        op("args/properties/athanor", json!({ "type": "boolean" })),
        op(
            "args/properties/own_athanor_id",
            json!({ "type": "boolean" }),
        ),
        op(
            "args/properties/athanor_name",
            json!({ "type": "string", "maxLength": 80 }),
        ),
        op(
            "args/properties/which_athanor",
            json!({ "type": "string", "enum": ["own", "shared"] }),
        ),
        stream("subject/properties/athanor", json!({ "type": "boolean" })),
        stream(
            "subject/properties/athanors",
            json!({ "type": "integer", "minimum": 0, "maximum": 9 }),
        ),
    ];
    let answers_no = vec![op(
        "answers/denied",
        json!({ "type": "object", "additionalProperties": false }),
    )];
    // Without a thread it is a call on the caller's own.
    let own_thread = vec![op("args/required", json!([])), op("resource", Value::Null)];
    let signs = signing("thread.rename", "credential_sharing");
    assert_eq!(problems_under(&signs, planted(signed_for)), "");
    let signs = signing("thread.rename", "restore_reenable");
    assert_eq!(problems_under(&signs, planted(signed_for_bare)), "");
    for changes in [
        nobodys,
        of_a_turn,
        asks_first,
        asks_each_time,
        asks_from_a_run,
        a_read,
        called_one,
        named_within,
        answers_no,
        own_thread,
        vec![op("cases", by_hand)],
    ] {
        let said = format!("{changes:?}");
        assert_eq!(problems(planted(changes)), "", "{said}");
    }
}

/// A rule nobody planted a violation of is one nobody has seen refuse.
#[test]
fn every_rule_has_a_violation_planted() {
    let said = |planted: Vec<Planted>| -> BTreeSet<&str> {
        planted.into_iter().map(|(.., said)| said).collect()
    };
    // A rule of a name has a test of its own, on the operation that has it.
    let mut operations = said(of_operations());
    operations.insert("its answer holds a secret that is said once: it needs replay: never");
    operations.insert("system.settle is judged by its card: it needs reduces_authority: by_card");
    operations.insert(
        "it says whom something is shared with: it needs the argument audience, and requires it",
    );
    operations.insert(PUBLISHES);
    operations.insert(TYPED_TWICE);
    operations.insert(SHOWS_A_CODE);
    assert_eq!(
        operations,
        OF_OPERATIONS.iter().map(|(why, _)| *why).collect()
    );
    assert_eq!(
        said(of_streams()),
        OF_STREAMS.iter().map(|(why, _)| *why).collect()
    );
    let of_a_name: Vec<_> = OF_NAMED_OPERATIONS.iter().map(|(why, _)| *why).collect();
    assert_eq!(
        of_a_name,
        [
            NO_STANDINGS,
            "the kernel alone sends this: it needs kernel_only: true",
            "kernel_only: true, and contracts/authority.json has others send this too",
            "this is signed for: fresh needs its row of the confirmation table",
            "fresh names a row, and contracts/authority.json signs this for under none",
            "it is the home's own to administer: it needs scope: home",
            EACH_TIME_OF_SOME,
        ]
    );
    assert_eq!(
        OF_NAMED_STREAMS.map(|(why, _)| why),
        [
            NO_STANDINGS,
            "the kernel alone reads this: it needs kernel_only: true",
            "kernel_only: true, and contracts/authority.json has others read this too",
            "it is the home's own to administer: it needs scope: home",
        ]
    );
}

const SIGNED_EACH_TIME: &str = "what is signed for and open to a turn has its person asked each \
                                time: it needs turn_card: once_only";

/// What a turn is to publish is its person's to allow each time, whatever
/// they allowed before. It is so of the one name, and of no other write.
#[test]
fn what_a_turn_publishes_is_asked_about_each_time() {
    let publishes = |name: &str, turn_card: &str| {
        let mut changes = on_turns(turn_card);
        if turn_card != "none" {
            changes.push(asked());
        }
        // Its person signs for it too, where they publish it themselves.
        if name == "entry.publish" {
            changes.push(op("fresh", json!("publication")));
        }
        let refused = named("entry", "compendium", name, changes);
        let said = said_of(&refused, name);
        said.into_iter().map(str::to_owned).collect::<Vec<_>>()
    };
    for turn_card in ["none", "scoped"] {
        assert_eq!(
            publishes("entry.publish", turn_card),
            [PUBLISHES, SIGNED_EACH_TIME]
        );
        assert_eq!(publishes("entry.pull", turn_card), [] as [&str; 0]);
    }
    assert_eq!(publishes("entry.publish", "once_only"), [] as [&str; 0]);
    // Nobody's turn does it, so there is nobody to ask: its person signs.
    let signed = vec![op("fresh", json!("publication"))];
    assert_eq!(named("entry", "compendium", "entry.publish", signed), "");
}

/// A caller class that a chat is of goes with a chat's ceiling, both ways:
/// what a ceiling names admits a chat, and nothing else does.
#[test]
fn what_a_chat_may_call_is_what_its_ceiling_names() {
    let only = |refused: &str, name: &str, expected: &[&str]| {
        assert_eq!(said_of(refused, name), expected, "{refused}");
        assert_eq!(refused.is_empty(), expected.is_empty(), "{refused}");
    };
    // What no ceiling names, open to a chat.
    for class in ["channel", "any"] {
        let refused = problems(planted(vec![op("caller", json!(class))]));
        only(&refused, "thread.rename", &[NO_STANDINGS]);
    }
    // What one does, closed to it.
    let mut held = tables();
    held["ceilings"][0]["operations"] = json!(["thread.rename"]);
    for (class, expected) in [
        ("person", &[NO_STANDINGS][..]),
        ("channel", &[]),
        ("any", &[]),
    ] {
        let of = |changes: Vec<Change>| problems_under(&held, planted(changes));
        only(
            &of(vec![op("caller", json!(class))]),
            "thread.rename",
            expected,
        );
        let both = vec![op("caller", json!("any")), stream("caller", json!(class))];
        only(&of(both), "thread.events", expected);
    }
    // A stream that is named no more is a person's again.
    held["ceilings"][0]["streams"] = json!([]);
    for class in ["channel", "any"] {
        let both = vec![op("caller", json!("any")), stream("caller", json!(class))];
        only(
            &problems_under(&held, planted(both)),
            "thread.events",
            &[NO_STANDINGS],
        );
    }
    // It is of any standing's ceiling, and of names that are there.
    held["ceilings"][2]["streams"] = json!(["thread.events"]);
    let any = vec![op("caller", json!("any"))];
    assert_eq!(problems_under(&held, planted(any)), "");
}

/// Whether a turn's person is asked is said of everything a turn may call,
/// and of nothing else: neither is guessed, and neither is passed over.
#[test]
fn what_a_turn_asks_first_is_said_where_a_turn_may_call() {
    // What is said of the file, after the line that it is refused.
    let refused = |changes: Vec<Change>| -> Vec<String> {
        let refused = problems(planted(changes));
        refused.lines().skip(1).map(str::to_owned).collect()
    };
    let place = format!("thread.yaml at {OP}/turn_card: ");
    for planes in [json!(["turn"]), json!(["external", "turn"])] {
        let unsaid = refused(vec![op("planes", planes.clone())]);
        let said = format!("thread.yaml at {OP}: \"turn_card\" is a required property");
        assert_eq!(unsaid, [said], "{planes}");
        let another = vec![op("planes", planes), op("turn_card", json!("always"))];
        let another = refused(another);
        assert!(
            another.len() == 1 && another[0].starts_with(&place),
            "{another:?}"
        );
    }
    for planes in [
        json!(["external"]),
        json!(["run"]),
        json!(["external", "run"]),
    ] {
        for turn_card in ["none", "scoped", "once_only"] {
            let of_nobody = refused(vec![
                op("planes", planes.clone()),
                op("turn_card", json!(turn_card)),
            ]);
            assert!(
                of_nobody.len() == 1 && of_nobody[0].starts_with(&place),
                "{of_nobody:?}"
            );
        }
    }
    // A stream is read, and asks nobody.
    let of_a_stream = refused(vec![stream("turn_card", json!("none"))]);
    assert!(
        of_a_stream.len() == 1 && of_a_stream[0].contains("'turn_card' was unexpected"),
        "{of_a_stream:?}"
    );
}

/// What administers the home is the home's, and what answers a card is
/// judged by the card: neither is its owner's to declare otherwise.
#[test]
fn what_is_the_homes_own_and_what_settles_a_card_are_declared_so() {
    let homes = "it is the home's own to administer: it needs scope: home";
    for (family, owner, name) in [
        ("door", "sanctum", "door.deny"),
        ("door", "sanctum", "door.list"),
        ("invitation", "sanctum", "invitation.revoke"),
        ("registry", "compendium", "registry.defaults"),
        ("settings", "sanctum", "settings.update"),
    ] {
        for scope in ["athanor", "none"] {
            let refused = scoped(scope, (family, owner, name), vec![]);
            assert_eq!(said_of(&refused, name), [homes], "{name} {scope}");
        }
        assert_eq!(named(family, owner, name, vec![]), "", "{name}");
    }
    // One that is signed for is the home's under its row all the same.
    let offers = ("registry", "compendium", "registry.offer");
    let signed = || vec![op("fresh", json!("registry_choice"))];
    let refused = scoped("athanor", offers, signed());
    assert_eq!(said_of(&refused, offers.2), [homes]);
    assert_eq!(scoped("home", offers, signed()), "");
    // The rest of that one's family is each person's own.
    let own = scoped(
        "athanor",
        ("registry", "compendium", "registry.set"),
        vec![],
    );
    assert_eq!(own, "");
    assert_eq!(named("decision", "sanctum", "decision.list", vec![]), "");
    let by_card = "system.settle is judged by its card: it needs reduces_authority: by_card";
    for reduces in [json!(true), json!(false)] {
        let settles = vec![
            op("kernel_only", json!(true)),
            op("reduces_authority", reduces),
        ];
        let refused = named("system", "sanctum", "system.settle", settles);
        assert_eq!(said_of(&refused, "system.settle"), [by_card]);
    }
}

/// Whatever the schema requires is missed by its name and at its place, and
/// so is `kernel_only` wherever a kernel could forward.
#[test]
fn a_field_that_is_left_out_is_never_guessed() {
    let schema = schema();
    let mut missed = 0;
    for (at, declaration) in [(OP, "Operation"), (STREAM, "Stream")] {
        let required = &schema["$defs"][declaration]["required"];
        let mut required: Vec<&str> = required
            .as_array()
            .unwrap()
            .iter()
            .filter_map(Value::as_str)
            .collect();
        for named in ["planes", "caller", "scope", "summary"] {
            assert!(required.contains(&named), "{declaration} requires {named}");
        }
        required.push("kernel_only");
        for field in required {
            let refused = problems(planted(vec![(format!("{at}/{field}"), Value::Null)]));
            let said = format!("thread.yaml at {at}: \"{field}\" is a required property");
            assert!(
                refused.lines().any(|line| line == said),
                "{field}: {refused}"
            );
            missed += 1;
        }
    }
    // Every one that decides who may call or what a lost answer means.
    assert_eq!(missed, 10 + 10);
    let operation = schema["$defs"]["Operation"]["required"].to_string();
    for named in ["effect", "replay", "args", "answers", "words"] {
        assert!(operation.contains(named), "{named}");
    }
}

/// A word that is none of a field's own is refused where it stands.
#[test]
fn a_field_has_one_of_its_own_words() {
    for (at, member, word) in [
        (OP, "effect", json!("delete")),
        (OP, "planes", json!(["outside"])),
        (OP, "planes", json!([])),
        (OP, "planes", json!(["external", "external"])),
        (OP, "caller", json!("admin")),
        (OP, "caller", json!("key")),
        (OP, "scope", json!("org")),
        (OP, "fresh", json!("always")),
        (OP, "replay", json!("idempotent")),
        (OP, "reduces_authority", json!("yes")),
        (OP, "recorded", json!("true")),
        (OP, "kernel_only", json!("no")),
        (STREAM, "lane", json!("fast")),
        (STREAM, "kind", json!("table")),
        (STREAM, "replay_window", json!({ "items": 10_001 })),
        (STREAM, "replay_window", json!({ "days": 1 })),
        (STREAM, "caller", json!("application")),
        (STREAM, "scope", json!("thread:own")),
    ] {
        let refused = problems(planted(vec![(format!("{at}/{member}"), word.clone())]));
        let place = format!("thread.yaml at {at}/{member}");
        assert!(refused.contains(&place), "{member} {word}: {refused}");
    }
    let refused = problems(planted(vec![op("retention", json!(30))]));
    assert!(refused.contains("'retention' was unexpected"), "{refused}");
}

/// What a type is not, said where it stands and by what it lacks.
#[test]
fn a_type_that_is_not_closed_and_bounded_is_refused() {
    let at = "/operations/thread.rename/args/properties/title";
    let text = |more: Value| {
        let mut text = json!({ "type": "string", "maxLength": 9 });
        for (name, value) in more.as_object().unwrap() {
            text[name] = value.clone();
        }
        text
    };
    for (kind, said) in [
        (
            json!({ "type": "string" }),
            "\"maxLength\" is a required property",
        ),
        (
            json!({ "type": "integer", "minimum": 0 }),
            "\"maximum\" is a required property",
        ),
        (
            json!({ "type": "integer", "maximum": 0 }),
            "\"minimum\" is a required property",
        ),
        (
            json!({ "type": "integer", "minimum": -9007199254740992_i64, "maximum": 0 }),
            "less than the minimum",
        ),
        (
            json!({ "type": "integer", "minimum": 0, "maximum": 9007199254740992_i64 }),
            "greater than the maximum",
        ),
        (
            list(&json!({ "type": "string" })),
            "\"maxLength\" is a required property",
        ),
        (
            json!({ "type": "array", "items": { "type": "boolean" } }),
            "\"maxItems\" is a required property",
        ),
        (
            json!({ "type": "object" }),
            "\"additionalProperties\" is a required property",
        ),
        (
            json!({ "type": "object", "additionalProperties": true }),
            "false was expected",
        ),
        (
            json!({ "type": "object", "additionalProperties": false, "patternProperties": {} }),
            "'patternProperties' was unexpected",
        ),
        (
            json!({ "x-document": { "maxBytes": 1 } }),
            "less than the minimum",
        ),
        (
            json!({ "x-document": {} }),
            "\"maxBytes\" is a required property",
        ),
        (
            text(json!({ "maxLength": 1_048_577 })),
            "greater than the maximum",
        ),
        (
            text(json!({ "maxLength": 1e30 })),
            "greater than the maximum",
        ),
        (text(json!({ "minLength": -1 })), "less than the minimum"),
        (
            text(json!({ "pattern": "^a$" })),
            "'pattern' was unexpected",
        ),
        (
            text(json!({ "x-rust": "prima::EntryId" })),
            "\"examples\" is a required property",
        ),
        (
            text(json!({ "contentEncoding": "base64" })),
            "\"base64url\" was expected",
        ),
        (json!({ "type": "null" }), "\"null\" is not one of"),
        (
            json!({ "type": ["string", "null"], "maxLength": 9 }),
            "is not one of",
        ),
        (json!({ "type": "number" }), "\"number\" is not one of"),
        (json!({}), "\"type\" is a required property"),
        (
            json!({ "type": "string", "enum": [] }),
            "has less than 1 item",
        ),
        (
            json!({ "type": "string", "enum": ["a", "a"] }),
            "non-unique elements",
        ),
        (
            json!({ "type": "string", "enum": ["a b"] }),
            "does not match",
        ),
        (
            json!({ "type": "string", "enum": ["self"] }),
            "is not allowed",
        ),
        (json!({ "oneOf": [] }), "has less than 2 items"),
        (json!({ "$ref": "#/$defs/title" }), "does not match"),
        (json!({ "$ref": "https://example.com/a" }), "does not match"),
        (
            json!({ "$ref": "#/$defs/ThreadRef", "maxLength": 4 }),
            "'maxLength' was unexpected",
        ),
    ] {
        let refused = problems(planted(vec![title(kind.clone())]));
        let lines: Vec<&str> = refused.lines().filter(|line| line.contains(at)).collect();
        assert!(
            lines.iter().any(|line| line.contains(said)),
            "{kind}: {refused}"
        );
    }
}

/// What the schema passes and whoever reads the file would lose.
#[test]
fn a_name_or_a_number_nobody_would_read_is_refused() {
    let mut twice = case(&json!({ "type": "boolean" }));
    twice["oneOf"][1] = twice["oneOf"][0].clone();
    let lost = json!({
        "type": "object", "additionalProperties": false, "required": ["held", "gone"],
        "properties": { "held": { "type": "boolean" } }
    });
    let other = json!({ "oneOf": [
        { "type": "object", "additionalProperties": false, "required": ["a"],
          "properties": { "b": { "type": "boolean" } } },
        { "type": "object", "additionalProperties": false, "required": ["c"],
          "properties": { "c": { "type": "boolean" } } }
    ] });
    for (why, change, said) in [
        (
            "a fraction",
            title(json!({ "type": "string", "maxLength": 80.0 })),
            "/title/maxLength: 80.0 is written as a fraction",
        ),
        (
            "a required name",
            title(lost),
            "/title: requires gone, and has no such property",
        ),
        (
            "a case's other name",
            title(other),
            "/title/oneOf/0: requires a, and has no such property",
        ),
        (
            "two cases of a name",
            title(twice),
            "/title: has two cases of the name plain",
        ),
        (
            "no properties",
            op("args/properties", Value::Null),
            "/args: requires thread, and has no such property",
        ),
    ] {
        let refused = problems(planted(vec![change]));
        assert!(refused.contains(said), "{why}: {refused}");
    }
    // A case's own arguments are a call's: they may say anything.
    let odd = json!([{
        "why": "a fraction", "expect": "refused",
        "args": { "thread": 0.5, "type": "object", "required": ["x"] }
    }]);
    assert_eq!(problems(planted(vec![op("cases", odd)])), "");
}

#[test]
fn a_family_is_its_owners_and_its_names_are_its_own() {
    for (why, changes, said) in [
        (
            "another owner's",
            vec![("/owner".into(), json!("opus"))],
            "opus does not own this family",
        ),
        (
            "nobody's",
            vec![("/owner".into(), json!("prima"))],
            "\"prima\" is not one of",
        ),
        (
            "no owner",
            vec![("/owner".into(), Value::Null)],
            "\"owner\" is a required property",
        ),
        (
            "no family",
            vec![("/family".into(), Value::Null)],
            "\"family\" is a required property",
        ),
        (
            "another family",
            vec![("/family".into(), json!("run"))],
            "declares another family",
        ),
        (
            "nothing in it",
            vec![
                ("/operations".into(), Value::Null),
                ("/streams".into(), Value::Null),
            ],
            "is not valid under any of the schemas",
        ),
        (
            "an operation of another family",
            vec![(
                "/operations/run.start".into(),
                base()["operations"]["thread.rename"].clone(),
            )],
            "run.start is not of this family",
        ),
        (
            "a stream of another family",
            vec![(
                "/streams/run.events".into(),
                base()["streams"]["thread.events"].clone(),
            )],
            "run.events is not of this family",
        ),
        (
            "an operation and a stream of one name",
            vec![(
                "/operations/thread.events".into(),
                base()["operations"]["thread.rename"].clone(),
            )],
            "thread.events is both an operation and a stream",
        ),
        (
            "a reference to nothing",
            vec![stream("item/$ref", json!("#/$defs/Lost"))],
            "$defs has no Lost",
        ),
        (
            "a type nothing refers to",
            vec![("/$defs/Spare".into(), json!({ "type": "boolean" }))],
            "nothing refers to $defs' Spare",
        ),
        (
            "a type that holds itself",
            vec![(
                "/$defs/Event/properties/at".into(),
                json!({ "$ref": "#/$defs/Event" }),
            )],
            "$defs' Event holds itself",
        ),
        (
            "an example out of bounds",
            vec![(
                "/$defs/ThreadRef/examples".into(),
                json!(["thr_01a09fee-045b-770b-b745-a62792bb87989"]),
            )],
            "an example is outside its bounds",
        ),
        (
            "an example of another type",
            vec![(
                "/$defs/ThreadRef/examples".into(),
                json!(["msg_01a09fee-045b-770b-b745-a62792bb8798"]),
            )],
            "an example is not written as its type is",
        ),
        (
            "an example that is not written in the encoding",
            vec![title(json!({
                "type": "string", "maxLength": 4, "contentEncoding": "base64url",
                "examples": ["a+b"]
            }))],
            "an example is not written in base64url",
        ),
        (
            "a type of an operation's own name",
            vec![
                (
                    "/$defs/ThreadRenameArgs".into(),
                    json!({ "type": "string", "maxLength": 9 }),
                ),
                title(json!({ "$ref": "#/$defs/ThreadRenameArgs" })),
            ],
            "ThreadRenameArgs: the generated code has a type of this name",
        ),
        (
            "a type of a stream's",
            vec![
                (
                    "/$defs/ThreadEventsSubject".into(),
                    json!({ "type": "boolean" }),
                ),
                title(json!({ "$ref": "#/$defs/ThreadEventsSubject" })),
            ],
            "ThreadEventsSubject: the generated code has a type of this name",
        ),
        (
            "a least past its most",
            vec![title(
                json!({ "type": "string", "minLength": 5, "maxLength": 4 }),
            )],
            "minLength is past maxLength",
        ),
        (
            "a least number past its most",
            vec![title(
                json!({ "type": "integer", "minimum": 5, "maximum": 4 }),
            )],
            "minimum is past maximum",
        ),
        (
            "an example of a number past its most",
            vec![title(json!({
                "type": "integer", "minimum": 0, "maximum": 4, "examples": [5]
            }))],
            "an example is outside its bounds",
        ),
        (
            "more items than there may be",
            vec![title(json!({
                "type": "array", "minItems": 5, "maxItems": 4, "items": { "type": "boolean" }
            }))],
            "minItems is past maxItems",
        ),
        (
            "words for some of its values",
            vec![title(json!({
                "type": "string", "enum": ["a", "b"], "x-words": { "a": "One" }
            }))],
            "x-words are not for each of its values and no other",
        ),
        (
            "words for a value that it has not",
            vec![title(json!({
                "type": "string", "enum": ["a"], "x-words": { "a": "One", "b": "Two" }
            }))],
            "x-words are not for each of its values and no other",
        ),
        (
            "a type of Rust's own name",
            vec![
                ("/$defs/String".into(), json!({ "type": "boolean" })),
                title(json!({ "$ref": "#/$defs/String" })),
            ],
            "String: the generated code has a type of this name",
        ),
    ] {
        let refused = problems(planted(changes));
        assert!(refused.contains(said), "{why}: {refused}");
    }
    let operation = &base()["operations"]["thread.rename"];
    for name in [
        "thread",
        "Thread.rename",
        "thread.re-name",
        "thread.a.b",
        "thread.",
        "thread.self",
    ] {
        let refused = problems(planted(vec![(
            format!("/operations/{name}"),
            operation.clone(),
        )]));
        assert!(
            refused.contains("thread.yaml at /operations"),
            "{name}: {refused}"
        );
    }
}

/// `words` are plain text, one line of it.
#[test]
fn words_are_plain_text() {
    for (member, words) in [
        ("words/title", "<b>Rename</b>"),
        ("words/title", ""),
        ("words/sentence", "One line\nand another"),
        ("words/labels/title", "A bell\u{7}"),
        ("summary", "Another\u{2028}line"),
        ("summary", "a tab\there"),
    ] {
        let refused = problems(planted(vec![op(member, json!(words))]));
        let place = format!("thread.yaml at {OP}/{member}");
        assert!(refused.contains(&place), "{words:?}: {refused}");
    }
    let whole = "Every sentence’s — words, “quoted” and in 日本語.";
    assert_eq!(
        problems(planted(vec![op("words/sentence", json!(whole))])),
        ""
    );
}

/// The example of the contracts' own document, whole where it elides.
#[test]
fn the_documents_example_is_a_family() {
    let share = r##"
family: share
owner: sanctum
operations:
  share.create:
    summary: Let someone else use something of yours.
    effect: write
    planes: [external]
    caller: person
    scope: athanor
    fresh: credential_sharing
    kernel_only: true
    replay: keyed
    reduces_authority: false
    recorded: true
    resource: { arg: subject, kind: share_subject }
    args:
      type: object
      additionalProperties: false
      required: [subject, audience]
      properties:
        subject:  { $ref: "#/$defs/Subject" }
        audience: { $ref: "#/$defs/Audience" }
    answers:
      shared:
        type: object
        additionalProperties: false
        required: [id, subject, audience]
        properties:
          id: { $ref: "#/$defs/ShareId" }
          subject: { $ref: "#/$defs/Subject" }
          audience: { $ref: "#/$defs/Audience" }
    comes_to: { shared: done }
    words:
      title: Share this
      sentence: They can use it. It stays yours, and you can stop sharing at any time.
      labels: { subject: What, audience: Shared with }
  share.list:
    summary: What you share, and what is shared with you.
    effect: read
    planes: [external, turn]
    turn_card: none
    caller: person
    scope: athanor
    kernel_only: false
    replay: safe
    args: { type: object, additionalProperties: false }
    answers:
      shares:
        type: object
        additionalProperties: false
        required: [shares]
        properties:
          shares: { type: array, maxItems: 100, items: { $ref: "#/$defs/ShareId" } }
    comes_to: { shares: done }
    words: { title: Shares }
streams:
  share.changes:
    summary: What becomes of what you share.
    subject: { type: object, additionalProperties: false }
    item: { $ref: "#/$defs/ShareChange" }
    lane: bulk
    kind: journal
    replay_window: { items: 500 }
    planes: [external]
    caller: person
    scope: athanor
    kernel_only: false
$defs:
  ShareId: { type: string, minLength: 1, maxLength: 40 }
  Subject: { type: string, minLength: 1, maxLength: 200 }
  Audience:
    type: string
    enum: [person, thread, everyone]
    x-words: { person: One person, thread: A thread, everyone: Everyone here }
  ShareChange:
    type: object
    additionalProperties: false
    required: [share]
    properties: { share: { $ref: "#/$defs/ShareId" } }
"##;
    let file = load::yaml("share.yaml", share).unwrap();
    let families = load::read(&schema(), &tables(), &[("share".to_owned(), file)]).unwrap();
    let list = &families[0].operations[1];
    // What is left out is what the document says it is.
    assert_eq!(list.name, "share.list");
    assert!(list.recorded && list.fresh.is_none());
    assert_eq!(list.reduces_authority, "false");
}

/// `prima::id::AthanorId` is `prima::AthanorId`, and no contract may say
/// so: what is decided by a type's name is decided by the one it has.
#[test]
fn a_type_of_prima_has_one_path_and_is_on_the_list() {
    let at = "/operations/thread.rename/args/properties/title";
    let of = |rust: &str| {
        problems(planted(vec![title(json!({
            "type": "string", "maxLength": 40, "x-rust": rust, "examples": ["ent_01a09fee-045b-770b-b745-a62792bb8798"]
        }))]))
    };
    for rust in [
        "prima::id::AthanorId",
        "prima::ScopeId",
        "prima::id::ScopeId",
        "prima::id::EntryId",
        "::prima::AthanorId",
        "prima::AthanorID",
        "prima::Secret",
        "sanctum::Found",
        // An object's, and this is a text.
        "prima::dest::Destination",
        "String",
    ] {
        let refused = of(rust);
        assert!(
            refused.contains(&format!("thread.yaml at {at}")),
            "{rust}: {refused}"
        );
    }
    assert_eq!(of("prima::EntryId"), "");
    assert!(of("prima::AthanorId").contains("names an athanor"));
}

/// The object around a case is how the case is spelled. A mark on it is
/// one nothing would read, so there is none.
#[test]
fn a_mark_on_a_cases_own_object_is_refused() {
    let at = "/operations/thread.rename/args/properties/title";
    for (mark, value) in [
        ("x-sealed", json!(true)),
        ("x-rust", json!("prima::dest::Destination")),
    ] {
        for place in ["", "/items"] {
            let mut case = json!({
                "type": "object", "additionalProperties": false, "required": ["kept"],
                "properties": { "kept": { "type": "string", "maxLength": 9 } }
            });
            let plain = json!({
                "type": "object", "additionalProperties": false, "required": ["plain"],
                "properties": { "plain": { "type": "boolean" } }
            });
            let held = |case: &Value| {
                let cases = json!({ "oneOf": [plain.clone(), case.clone()] });
                if place.is_empty() {
                    cases
                } else {
                    json!({ "type": "array", "maxItems": 2, "items": cases })
                }
            };
            let mut unmarked = base();
            *unmarked.pointer_mut(at).unwrap() = held(&case);
            assert_eq!(problems(unmarked), "", "{mark}{place}");
            case[mark] = value.clone();
            let mut marked = base();
            *marked.pointer_mut(at).unwrap() = held(&case);
            let refused = problems(marked);
            let marked = format!("thread.yaml at {at}{place}/oneOf/1/{mark}: ");
            assert!(refused.contains(&marked), "{mark}{place}: {refused}");
        }
    }
}

/// Each family is its one owner's, however many operations it has.
#[test]
fn a_family_that_is_another_owner_s_is_refused() {
    for (owner, families) in OWNERS {
        for held in families {
            for (by, _) in OWNERS {
                let mut family = Family::read(&base());
                (family.name, family.owner) = ((*held).to_owned(), by.to_owned());
                family.operations.clear();
                family.streams.clear();
                let problems = catalog(&[family], &authority());
                let refused = format!("{held}.yaml: {by} does not own this family");
                assert_eq!(problems.contains(&refused), by != owner, "{problems:?}");
            }
        }
    }
}

#[test]
fn an_admission_route_belongs_to_one_entry() {
    let table = json!({
        "doors": [{ "route": "GET /sync" }],
        "entries": [
            { "name": "A", "routes": ["GET /a"] },
            { "name": "B", "routes": ["GET /a", "GET /sync"] }
        ]
    });
    assert_eq!(admission(&table).len(), 2);
}

#[test]
fn a_member_given_twice_is_refused() {
    for text in [
        "a: 1\na: 2\n",
        "operations:\n  a.b: { effect: read }\n  a.b: { effect: write }\n",
    ] {
        let refused = load::yaml("a.yaml", text).unwrap_err();
        assert!(refused.contains("duplicate"), "{refused}");
    }
}
