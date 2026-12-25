// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a schema cannot say: the declarations that contradict themselves,
//! and the names that lead nowhere.

use std::collections::{BTreeMap, BTreeSet};

use serde_json::Value;

use crate::model::{Family, Object, Operation, Stream, Type, halves};

/// Each owner's families, and the most operations they may hold between
/// them. Raising a ceiling is a decision the pull request states.
const OWNERS: [(&str, &[&str], usize); 5] = [
    (
        "sanctum",
        &[
            "session",
            "athanor",
            "shared_thread",
            "channel",
            "vault",
            "share",
            "key",
            "pairing",
            "system",
            "decision",
            "door",
            "invitation",
            "settings",
        ],
        32,
    ),
    (
        "compendium",
        &["entry", "build", "source", "registry", "layout", "frame"],
        16,
    ),
    (
        "opus",
        &[
            "run",
            "schedule",
            "webhook",
            "feed",
            "program",
            "toolserver",
            "file",
            "usage",
        ],
        30,
    ),
    ("aqua", &["thread", "message", "crew", "note", "card"], 11),
    ("aqua-memory", &["memory"], 3),
];

// The schema lists every type of Prima a contract may name, each by one path.

/// Those that name a thread: either kind, the caller's own, and one they sit
/// in.
const THREAD_TYPES: [&str; 3] = [
    "prima::ThreadRef",
    "prima::ThreadId",
    "prima::SharedThreadId",
];

/// The one that names an athanor. Which one a call reaches is its caller's
/// own, and nothing a call says chooses it.
const ATHANOR_TYPE: &str = "prima::AthanorId";

pub fn catalog(families: &[Family]) -> Vec<String> {
    let mut problems = Vec::new();
    let mut held: BTreeMap<&str, usize> = BTreeMap::new();
    for family in families {
        *held.entry(&family.owner).or_default() += family.operations.len();
        of_family(family, &mut problems);
    }
    for (owner, families, ceiling) in OWNERS {
        let count = held.get(owner).copied().unwrap_or(0);
        if count > ceiling {
            let families = families.join(", ");
            problems.push(format!(
                "{owner} holds {count} operations in {families}, and its ceiling is {ceiling}"
            ));
        }
    }
    problems
}

fn of_family(family: &Family, problems: &mut Vec<String>) {
    let file = format!("{}.yaml", family.name);
    let owned = OWNERS
        .iter()
        .any(|(owner, families, _)| *owner == family.owner && families.contains(&&*family.name));
    if !owned {
        problems.push(format!("{file}: {} does not own this family", family.owner));
    }

    let names = family.operations.iter().map(|op| &op.name);
    for name in names.chain(family.streams.iter().map(|stream| &stream.name)) {
        if halves(name).0 != family.name {
            problems.push(format!("{file}: {name} is not of this family"));
        }
    }
    let actions: Vec<&str> = family
        .operations
        .iter()
        .map(|op| halves(&op.name).1)
        .collect();
    for stream in &family.streams {
        if actions.contains(&halves(&stream.name).1) {
            problems.push(format!(
                "{file}: {} is both an operation and a stream",
                stream.name
            ));
        }
    }

    let unnamed = lost_references(family);
    if !unnamed.is_empty() {
        // What follows reads through the references.
        problems.extend(unnamed.into_iter().map(|why| format!("{file}: {why}")));
        return;
    }
    let mut say = |name: &str, whys: Vec<&str>| {
        problems.extend(whys.into_iter().map(|why| format!("{file}: {name}: {why}")));
    };
    for op in &family.operations {
        say(&op.name, of_operation(family, op));
    }
    for stream in &family.streams {
        say(&stream.name, of_stream(family, stream));
    }
    for (name, kind) in &family.defs {
        say(name, of_type(kind));
    }
}

/// References to no type, types nothing refers to, and types that hold
/// themselves.
fn lost_references(family: &Family) -> Vec<String> {
    let mut problems = Vec::new();
    let mut waiting: Vec<&str> = Vec::new();
    for op in &family.operations {
        waiting.extend(op.args.refs());
        waiting.extend(op.answers.iter().flat_map(|(_, kind)| kind.refs()));
    }
    for stream in &family.streams {
        waiting.extend(stream.subject.refs());
        waiting.push(&stream.item);
    }
    let mut seen = BTreeSet::new();
    while let Some(name) = waiting.pop() {
        if !seen.insert(name) {
            continue;
        }
        match family.defs.get(name) {
            Some(kind) => waiting.extend(kind.refs()),
            None => problems.push(format!("$defs has no {name}")),
        }
    }
    for name in family.defs.keys() {
        if !seen.contains(name.as_str()) {
            problems.push(format!("nothing refers to $defs' {name}"));
        }
    }
    for name in family.defs.keys() {
        let mut inside = BTreeSet::new();
        let mut waiting = family.defs[name].refs();
        while let Some(inner) = waiting.pop() {
            if inner == name {
                problems.push(format!("$defs' {name} holds itself"));
                break;
            }
            if inside.insert(inner) {
                waiting.extend(family.defs.get(inner).map(Type::refs).unwrap_or_default());
            }
        }
    }
    problems
}

fn of_operation(family: &Family, op: &Operation) -> Vec<&'static str> {
    let external = op.planes.iter().any(|plane| plane == "external");
    let read = op.effect == "read";
    let keys = op.caller == "key" || op.caller == "any";
    let resource = op.resource.as_ref().map(|(arg, _)| op.args.field(arg));
    let rules = [
        (
            op.cli && !op.mcp,
            "cli needs mcp: the command line speaks nothing else",
        ),
        (
            (op.cli || op.mcp) && !keys,
            "cli and mcp need a caller that may be a key: neither presents a person",
        ),
        (
            op.kernel_only && !external,
            "kernel_only needs the external plane",
        ),
        (
            op.requestable && op.kernel_only,
            "requestable and kernel_only contradict: a frame may not ask for what frames may not do",
        ),
        (
            op.requestable && !matches!(op.caller.as_str(), "person" | "any"),
            "requestable needs a caller that may be a person, who approves it",
        ),
        (
            keys && holds(family, &Type::Object(op.args.clone()), &is_sealed),
            "an operation that takes a sealed secret needs caller: person",
        ),
        (!op.recorded && !read, "recorded: false is for a read alone"),
        (
            op.reduces_authority != "false" && read,
            "a read reduces no authority",
        ),
        (
            op.reduces_authority == "by_card" && op.name != "system.settle",
            "reduces_authority: by_card is system.settle's alone",
        ),
        (op.fresh.is_some() && read, "a read needs no confirmation"),
        (
            op.fresh.is_some() && !external,
            "fresh needs the external plane: nobody else can sign",
        ),
        (
            is_unplaced(family, &op.scope, &op.args),
            "a thread's scope needs an argument that names the thread",
        ),
        (
            names_two_threads(family, &op.args),
            "a call reaches one thread, and two arguments name one",
        ),
        (
            holds(family, &Type::Object(op.args.clone()), &names_athanor),
            "an argument names an athanor: a call reaches its caller's own and no other",
        ),
        (resource == Some(None), "resource names no argument"),
        (
            op.effect == "destructive" && !matches!(resource, Some(Some(field)) if field.required),
            "a destructive operation needs a resource whose argument is required",
        ),
        (
            op.words
                .labels
                .keys()
                .any(|name| op.args.field(name).is_none()),
            "words label an argument there is none of",
        ),
        (
            op.words.labels.keys().any(|name| {
                let labelled = op.args.field(name);
                labelled.is_some_and(|field| holds(family, &field.kind, &is_sealed))
            }),
            "words label a sealed secret: what has a label is shown to a person",
        ),
    ];
    broken(rules)
        .into_iter()
        .chain(of_object(&op.args))
        .chain(of_answers(op))
        .collect()
}

fn of_answers(op: &Operation) -> Vec<&'static str> {
    op.answers
        .iter()
        .flat_map(|(_, kind)| of_type(kind))
        .collect()
}

fn of_stream(family: &Family, stream: &Stream) -> Vec<&'static str> {
    let external = stream.planes.iter().any(|plane| plane == "external");
    let rules = [
        (
            stream.kernel_only && !external,
            "kernel_only needs the external plane",
        ),
        (
            is_unplaced(family, &stream.scope, &stream.subject),
            "a thread's scope needs an argument that names the thread",
        ),
        (
            names_two_threads(family, &stream.subject),
            "a call reaches one thread, and two arguments name one",
        ),
        (
            holds(
                family,
                &Type::Object(stream.subject.clone()),
                &names_athanor,
            ),
            "an argument names an athanor: a call reaches its caller's own and no other",
        ),
        (
            holds(family, &Type::Object(stream.subject.clone()), &is_sealed),
            "a stream's subject holds a sealed secret",
        ),
        (
            stream.kind != "journal" && stream.replay_items > 0,
            "only a journal keeps items to replay",
        ),
    ];
    broken(rules)
        .into_iter()
        .chain(of_object(&stream.subject))
        .collect()
}

fn broken<const N: usize>(rules: [(bool, &'static str); N]) -> Vec<&'static str> {
    rules
        .into_iter()
        .filter(|(broken, _)| *broken)
        .map(|(_, why)| why)
        .collect()
}

/// The type of Prima by which `kind` names a thread, or none.
pub fn thread_type<'a>(family: &'a Family, kind: &'a Type) -> Option<&'a str> {
    match family.resolved(kind) {
        Type::Text {
            rust: Some(rust), ..
        } if THREAD_TYPES.contains(&rust.as_str()) => Some(rust),
        _ => None,
    }
}

/// How many arguments name a thread.
fn threads<'a>(family: &'a Family, object: &'a Object) -> impl Iterator<Item = &'a str> {
    let fields = object.fields.iter();
    fields.filter_map(|field| thread_type(family, &field.kind))
}

/// Whether a thread's scope is declared and no argument can name a thread of
/// it: one of the caller's own is no shared one.
fn is_unplaced(family: &Family, scope: &str, object: &Object) -> bool {
    match scope {
        "thread" => threads(family, object).next().is_none(),
        "shared" => threads(family, object).all(|kind| kind == "prima::ThreadId"),
        _ => false,
    }
}

fn names_two_threads(family: &Family, object: &Object) -> bool {
    threads(family, object).count() > 1
}

fn names_athanor(kind: &Type) -> bool {
    matches!(kind, Type::Text { rust: Some(rust), .. } if rust == ATHANOR_TYPE)
}

fn is_sealed(kind: &Type) -> bool {
    matches!(kind, Type::Object(object) if object.sealed)
}

/// Whether `found` is so of `kind` or of anything a value of it can hold:
/// through every reference, member, item and case.
fn holds(family: &Family, kind: &Type, found: &dyn Fn(&Type) -> bool) -> bool {
    let kind = family.resolved(kind);
    found(kind)
        || match kind {
            Type::Object(object) => object
                .fields
                .iter()
                .any(|field| holds(family, &field.kind, found)),
            Type::List { items, .. } => holds(family, items, found),
            Type::OneOf(cases) => cases.iter().any(|(_, kind)| holds(family, kind, found)),
            Type::Ref(_)
            | Type::Text { .. }
            | Type::Enum(_)
            | Type::Integer { .. }
            | Type::Boolean
            | Type::Document { .. } => false,
        }
}

fn of_object(object: &Object) -> Vec<&'static str> {
    object
        .fields
        .iter()
        .flat_map(|field| of_type(&field.kind))
        .collect()
}

/// Bounds no value meets, and examples outside them.
fn of_type(kind: &Type) -> Vec<&'static str> {
    match kind {
        Type::Text {
            min, max, examples, ..
        } => {
            let within = |text: &String| (*min..=*max).contains(&(text.chars().count() as u64));
            broken([
                (min > max, "minLength is past maxLength"),
                (
                    !examples.iter().all(within),
                    "an example is outside its bounds",
                ),
            ])
        }
        Type::Integer { min, max } => broken([(min > max, "minimum is past maximum")]),
        Type::List { items, min, max } => {
            let mut problems = broken([(min > max, "minItems is past maxItems")]);
            problems.extend(of_type(items));
            problems
        }
        Type::Object(object) => of_object(object),
        Type::OneOf(cases) => cases.iter().flat_map(|(_, kind)| of_type(kind)).collect(),
        Type::Ref(_) | Type::Enum(_) | Type::Boolean | Type::Document { .. } => Vec::new(),
    }
}

/// Entries and routes named twice.
pub fn admission(table: &Value) -> Vec<String> {
    let entries = table["entries"].as_array().into_iter().flatten();
    let doors = table["doors"].as_array().into_iter().flatten();
    let mut names: Vec<&str> = entries
        .clone()
        .filter_map(|entry| entry["name"].as_str())
        .collect();
    let routes = entries.flat_map(|entry| entry["routes"].as_array().into_iter().flatten());
    names.extend(routes.filter_map(Value::as_str));
    names.extend(doors.filter_map(|door| door["route"].as_str()));
    let mut seen = BTreeSet::new();
    names
        .into_iter()
        .filter(|name| !seen.insert(*name))
        .map(|name| format!("{}: {name} is named twice", crate::load::ADMISSION))
        .collect()
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;
    use crate::load;

    fn schema() -> Value {
        serde_json::from_str(include_str!("../../schema/catalog.schema.json")).unwrap()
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
                "caller": "any",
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
                    "type": "string", "maxLength": 9, "x-rust": "prima::ThreadRef",
                    "examples": ["thr_1"]
                },
                "Event": {
                    "type": "object", "additionalProperties": false,
                    "properties": { "at": { "type": "integer", "minimum": 0, "maximum": 9 } }
                }
            }
        })
    }

    fn problems(value: Value) -> String {
        load::read(&schema(), &[("thread".to_owned(), value)])
            .err()
            .unwrap_or_default()
    }

    #[test]
    fn the_base_is_not_refused() {
        assert_eq!(problems(base()), "");
    }

    /// Each change to the base, and what its refusal says.
    #[test]
    fn what_contradicts_itself_is_refused() {
        let op = "/operations/thread.rename";
        let sealed = json!({
            "type": "object", "additionalProperties": false, "x-sealed": true, "properties": {}
        });
        let athanor = json!({
            "type": "string", "maxLength": 40, "x-rust": "prima::AthanorId", "examples": ["ath_1"]
        });
        // One of three ways a value holds another.
        let member = |held: &Value| {
            json!({
                "type": "object", "additionalProperties": false, "properties": { "held": held }
            })
        };
        let list = |held: &Value| json!({ "type": "array", "maxItems": 4, "items": held });
        let case = |held: &Value| {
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
        };
        let title = |held: Value| vec![(format!("{op}/args/properties/title"), held)];
        let subject = "/streams/thread.events/subject/properties/title";
        /// Why, each path and what is put there (nothing removes it), and
        /// what the refusal says.
        type Case = (&'static str, Vec<(String, Value)>, &'static str);
        let cases: Vec<Case> = vec![
            (
                "no caller",
                vec![(format!("{op}/caller"), Value::Null)],
                "\"caller\" is a required",
            ),
            (
                "no effect",
                vec![(format!("{op}/effect"), Value::Null)],
                "\"effect\" is a required",
            ),
            (
                "no planes",
                vec![(format!("{op}/planes"), Value::Null)],
                "\"planes\" is a required",
            ),
            (
                "no scope",
                vec![(format!("{op}/scope"), Value::Null)],
                "\"scope\" is a required",
            ),
            (
                "no replay",
                vec![(format!("{op}/replay"), Value::Null)],
                "\"replay\" is a required",
            ),
            (
                "no kernel_only on an external operation",
                vec![(format!("{op}/kernel_only"), Value::Null)],
                "\"kernel_only\" is a required",
            ),
            (
                "no kernel_only on an external stream",
                vec![("/streams/thread.events/kernel_only".into(), Value::Null)],
                "\"kernel_only\" is a required",
            ),
            (
                "cli alone",
                vec![(format!("{op}/cli"), json!(true))],
                "cli needs mcp",
            ),
            (
                "mcp for a person",
                vec![
                    (format!("{op}/mcp"), json!(true)),
                    (format!("{op}/caller"), json!("person")),
                ],
                "cli and mcp need a caller",
            ),
            (
                "kernel_only on the run plane",
                vec![
                    (format!("{op}/kernel_only"), json!(true)),
                    (format!("{op}/planes"), json!(["run"])),
                ],
                "kernel_only needs the external plane",
            ),
            (
                "requestable and kernel_only",
                vec![
                    (format!("{op}/kernel_only"), json!(true)),
                    (format!("{op}/requestable"), json!(true)),
                ],
                "requestable and kernel_only contradict",
            ),
            (
                "requestable by a key",
                vec![
                    (format!("{op}/caller"), json!("key")),
                    (format!("{op}/requestable"), json!(true)),
                ],
                "requestable needs a caller",
            ),
            (
                "a sealed secret from any caller",
                title(sealed.clone()),
                "needs caller: person",
            ),
            (
                "one in an object",
                title(member(&sealed)),
                "needs caller: person",
            ),
            (
                "one in a list",
                title(list(&sealed)),
                "needs caller: person",
            ),
            (
                "one in a case",
                title(case(&sealed)),
                "needs caller: person",
            ),
            (
                "one in a case in a list in an object",
                title(member(&list(&case(&sealed)))),
                "needs caller: person",
            ),
            (
                "one by way of a type in a list",
                vec![
                    ("/$defs/Kept".into(), sealed.clone()),
                    (
                        format!("{op}/args/properties/title"),
                        list(&json!({ "$ref": "#/$defs/Kept" })),
                    ),
                ],
                "needs caller: person",
            ),
            (
                "one in a stream's subject",
                vec![(subject.into(), list(&sealed))],
                "subject holds a sealed secret",
            ),
            (
                "an athanor as an argument",
                title(athanor.clone()),
                "names an athanor",
            ),
            (
                "one in a case in a list",
                title(list(&case(&athanor))),
                "names an athanor",
            ),
            (
                "a sealed secret with a label",
                vec![
                    (format!("{op}/caller"), json!("person")),
                    (format!("{op}/args/properties/title"), sealed.clone()),
                ],
                "words label a sealed secret",
            ),
            (
                "an athanor in a stream's subject",
                vec![(subject.into(), member(&athanor))],
                "names an athanor",
            ),
            (
                "two threads",
                title(json!({ "$ref": "#/$defs/ThreadRef" })),
                "two arguments name one",
            ),
            (
                "a shared thread's scope and a thread of the caller's own",
                vec![
                    (format!("{op}/scope"), json!("shared")),
                    ("/streams/thread.events/scope".into(), json!("shared")),
                    ("/$defs/ThreadRef/x-rust".into(), json!("prima::ThreadId")),
                ],
                "a thread's scope needs an argument",
            ),
            (
                "an unrecorded write",
                vec![(format!("{op}/recorded"), json!(false))],
                "recorded: false is for a read",
            ),
            (
                "a read that reduces authority",
                vec![
                    (format!("{op}/effect"), json!("read")),
                    (format!("{op}/reduces_authority"), json!(true)),
                ],
                "a read reduces no authority",
            ),
            (
                "by_card elsewhere",
                vec![(format!("{op}/reduces_authority"), json!("by_card"))],
                "by_card is system.settle's",
            ),
            (
                "a fresh read",
                vec![
                    (format!("{op}/effect"), json!("read")),
                    (format!("{op}/fresh"), json!("credential_entry")),
                ],
                "a read needs no confirmation",
            ),
            (
                "fresh on the turn plane",
                vec![
                    (format!("{op}/planes"), json!(["turn"])),
                    (format!("{op}/fresh"), json!("credential_entry")),
                ],
                "fresh needs the external plane",
            ),
            (
                "a thread's scope and no thread",
                vec![(
                    format!("{op}/args/properties/thread"),
                    json!({ "type": "boolean" }),
                )],
                "a thread's scope needs an argument",
            ),
            (
                "a destructive operation without a resource",
                vec![
                    (format!("{op}/effect"), json!("destructive")),
                    (format!("{op}/resource"), Value::Null),
                ],
                "a destructive operation needs a resource",
            ),
            (
                "a resource that is no argument",
                vec![(format!("{op}/resource/arg"), json!("other"))],
                "resource names no argument",
            ),
            (
                "a label for no argument",
                vec![(format!("{op}/words/labels/other"), json!("Other"))],
                "words label an argument there is none of",
            ),
            (
                "an open object",
                vec![(format!("{op}/args/additionalProperties"), json!(true))],
                "thread.yaml at /operations/thread.rename/args",
            ),
            (
                "a text without a bound",
                vec![(
                    format!("{op}/args/properties/title"),
                    json!({ "type": "string" }),
                )],
                "thread.yaml at /operations/thread.rename/args/properties/title",
            ),
            (
                "words that are markup",
                vec![(format!("{op}/words/title"), json!("<b>Rename</b>"))],
                "thread.yaml at /operations/thread.rename/words/title",
            ),
            (
                "another owner's",
                vec![("/owner".into(), json!("opus"))],
                "opus does not own",
            ),
            (
                "another family",
                vec![("/family".into(), json!("run"))],
                "declares another family",
            ),
            (
                "a reference to nothing",
                vec![(
                    "/streams/thread.events/item/$ref".into(),
                    json!("#/$defs/Lost"),
                )],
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
                vec![("/$defs/ThreadRef/examples".into(), json!(["thr_123456789"]))],
                "an example is outside its bounds",
            ),
        ];
        for (why, changes, said) in cases {
            let mut value = base();
            for (path, change) in changes {
                let (parent, name) = path.rsplit_once('/').unwrap();
                let parent = value.pointer_mut(parent).unwrap().as_object_mut().unwrap();
                if change.is_null() {
                    assert!(parent.remove(name).is_some(), "{path}");
                } else {
                    parent.insert(name.to_owned(), change);
                }
            }
            let problems = problems(value);
            assert!(problems.contains(said), "{why}: {problems}");
        }
    }

    /// `prima::id::AthanorId` is `prima::AthanorId`, and no contract may say
    /// so: what is decided by a type's name is decided by the one it has.
    #[test]
    fn a_type_of_prima_has_one_path_and_is_on_the_list() {
        let at = "/operations/thread.rename/args/properties/title";
        let of = |rust: &str| {
            let mut value = base();
            let title = json!({
                "type": "string", "maxLength": 40, "x-rust": rust, "examples": ["ath_1"]
            });
            *value.pointer_mut(at).unwrap() = title;
            problems(value)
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
                assert!(
                    refused.contains(&format!("thread.yaml at {at}: ")),
                    "{mark}{place}: {refused}"
                );
            }
        }
    }

    #[test]
    fn an_owner_past_its_ceiling_is_refused() {
        let mut family = Family::read(&base());
        family.operations = vec![family.operations[0].clone(); 12];
        let problems = catalog(&[family]);
        assert!(
            problems.iter().any(|why| why.contains("its ceiling is 11")),
            "{problems:?}"
        );
    }

    #[test]
    fn an_admission_route_belongs_to_one_entry() {
        let table = json!({
            "doors": [{ "route": "POST /mcp" }],
            "entries": [
                { "name": "A", "routes": ["GET /a"] },
                { "name": "B", "routes": ["GET /a", "POST /mcp"] }
            ]
        });
        assert_eq!(admission(&table).len(), 2);
    }

    #[test]
    fn a_member_given_twice_is_refused() {
        assert!(load::yaml("a.yaml", "a: 1\na: 2\n").is_err());
    }
}
