// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a schema cannot say: the declarations that contradict themselves,
//! and the names that lead nowhere.
//!
//! Each rule is a line of a table: why it refuses, and what it is true of.
//! A test plants a violation of every one, and fails for a rule nobody
//! planted one of.

use std::collections::{BTreeMap, BTreeSet};

use serde_json::Value;

use crate::model::{Case, Family, Object, Operation, Stream, Type, halves};
use crate::shape;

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
/// What an argument that is a plain text would name one by.
const ATHANOR_NAMES: [&str; 4] = ["athanor", "athanor_id", "athanor_ids", "athanors"];
const ATHANOR_PREFIX: &str = "ath_";

/// What the kernel alone sends: whatever settles or reads a card, carries a
/// secret, chooses who something is shared with or lets a key, a chat or a
/// device act. A session cannot tell the kernel from a frame, so the kernel
/// is told what never to forward.
const KERNELS: [&str; 13] = [
    "channel.pair",
    "key.create",
    "session.end",
    "session.lock",
    "share.audience",
    "share.create",
    "system.answers",
    "system.cards",
    "system.forget",
    "system.settle",
    "vault.authorize",
    "vault.intake",
    "vault.put",
];

/// Those whose answer holds a secret that is kept as a hash alone: nobody
/// can say it again.
const SAID_ONCE: [&str; 3] = ["channel.pair", "invitation.create", "key.create"];

/// What a refusal is called. A call that is not done answers with one, and
/// with no variant of its answer.
const REFUSALS: [&str; 5] = ["denied", "error", "refusal", "refusals", "refused"];

/// Names of types that the generated Rust or TypeScript has of its own.
const TAKEN_TYPES: [&str; 14] = [
    "Array",
    "Box",
    "Err",
    "None",
    "Ok",
    "Operations",
    "Option",
    "Record",
    "Result",
    "Self",
    "Some",
    "Streams",
    "String",
    "Vec",
];

/// Why a declaration is refused, and what it is refused for.
type Rule<T> = (&'static str, fn(&Family, &T) -> bool);

const OF_OPERATIONS: [Rule<Operation>; 31] = [
    (
        "cli needs mcp: the command line speaks nothing else",
        |_, op| op.cli && !op.mcp,
    ),
    (
        "cli and mcp need a caller that may be a key: neither presents a person",
        |_, op| (op.cli || op.mcp) && !may_be_key(op),
    ),
    (
        "mcp needs the external plane: an agent calls from no other",
        |_, op| op.mcp && !is_external(&op.planes),
    ),
    ("kernel_only needs the external plane", |_, op| {
        op.kernel_only && !is_external(&op.planes)
    }),
    (
        "requestable and kernel_only contradict: a frame may not ask for what frames may not do",
        |_, op| op.requestable && op.kernel_only,
    ),
    (
        "requestable needs a caller that may be a person, who approves it",
        |_, op| op.requestable && !matches!(op.caller.as_str(), "person" | "any"),
    ),
    (
        "requestable needs the external plane: it is done as the person who approved it",
        |_, op| op.requestable && !is_external(&op.planes),
    ),
    (
        "an operation that takes a sealed secret needs caller: person",
        |family, op| op.caller != "person" && takes_secret(family, op),
    ),
    (
        "an operation that takes a sealed secret needs kernel_only: true",
        |family, op| !op.kernel_only && takes_secret(family, op),
    ),
    (
        "the kernel alone sends this: it needs kernel_only: true",
        |_, op| KERNELS.contains(&&*op.name) && !op.kernel_only,
    ),
    (
        "its answer holds a secret that is said once: it needs replay: never",
        |_, op| SAID_ONCE.contains(&&*op.name) && op.replay != "never",
    ),
    ("recorded: false is for a read alone", |_, op| {
        !op.recorded && !is_read(op)
    }),
    ("a read reduces no authority", |_, op| {
        op.reduces_authority != "false" && is_read(op)
    }),
    (
        "reduces_authority: by_card is system.settle's alone",
        |_, op| op.reduces_authority == "by_card" && op.name != "system.settle",
    ),
    ("a read needs no confirmation", |_, op| {
        op.fresh.is_some() && is_read(op)
    }),
    (
        "fresh needs the external plane: nobody else can sign",
        |_, op| op.fresh.is_some() && !is_external(&op.planes),
    ),
    (
        "fresh needs a resource whose argument is required: the card names what is signed for",
        |_, op| op.fresh.is_some() && !names_resource(op),
    ),
    (
        "fresh needs words that label an argument: the card shows what has a label and nothing else",
        |_, op| op.fresh.is_some() && op.words.labels.is_empty(),
    ),
    (
        "a read is asked again as it is: replay: keyed is for what does something",
        |_, op| op.is_keyed() && is_read(op),
    ),
    (
        "replay: keyed needs a caller who is somebody: a key is its caller's own",
        |_, op| op.is_keyed() && op.caller == "anonymous",
    ),
    (
        "caller: anonymous needs scope: none: nobody has no athanor, thread or home",
        |_, op| op.caller == "anonymous" && op.scope != "none",
    ),
    (
        "a thread's scope needs an argument that names the thread",
        |family, op| is_unplaced(family, &op.scope, &op.args),
    ),
    (
        "a call reaches one thread, and two arguments name one",
        |family, op| names_two_threads(family, &op.args),
    ),
    (
        "an argument names an athanor: a call reaches its caller's own and no other",
        |family, op| names_athanor(family, &op.args),
    ),
    ("resource names no argument", |_, op| {
        let resource = op.resource.as_ref();
        resource.is_some_and(|(arg, _)| op.args.field(arg).is_none())
    }),
    (
        "a destructive operation needs a resource whose argument is required",
        |_, op| op.effect == "destructive" && !names_resource(op),
    ),
    ("words label an argument there is none of", |_, op| {
        let mut labels = op.words.labels.keys();
        labels.any(|name| op.args.field(name).is_none())
    }),
    (
        "words label a sealed secret: what has a label is shown to a person",
        |family, op| {
            let mut labelled = op.words.labels.keys().filter_map(|it| op.args.field(it));
            labelled.any(|field| holds_secret(family, &field.kind))
        },
    ),
    (
        "an answer is called a refusal: a call that is not done answers with none of its variants",
        |_, op| {
            let mut answers = op.answers.iter();
            answers.any(|(name, _)| REFUSALS.contains(&&**name))
        },
    ),
    (
        "an answer holds a sealed secret: nobody reads one back",
        |family, op| {
            let mut answers = op.answers.iter();
            answers.any(|(_, kind)| holds_secret(family, kind))
        },
    ),
    (
        "a case is accepted, and its schema refuses it",
        |family, op| has_refused_case(family, &op.args, &op.cases),
    ),
];

const OF_STREAMS: [Rule<Stream>; 9] = [
    ("kernel_only needs the external plane", |_, stream| {
        stream.kernel_only && !is_external(&stream.planes)
    }),
    (
        "the kernel alone reads this: it needs kernel_only: true",
        |_, stream| KERNELS.contains(&&*stream.name) && !stream.kernel_only,
    ),
    (
        "caller: anonymous needs scope: none: nobody has no athanor, thread or home",
        |_, stream| stream.caller == "anonymous" && stream.scope != "none",
    ),
    (
        "a thread's scope needs an argument that names the thread",
        |family, stream| is_unplaced(family, &stream.scope, &stream.subject),
    ),
    (
        "a call reaches one thread, and two arguments name one",
        |family, stream| names_two_threads(family, &stream.subject),
    ),
    (
        "an argument names an athanor: a call reaches its caller's own and no other",
        |family, stream| names_athanor(family, &stream.subject),
    ),
    ("a stream holds a sealed secret", |family, stream| {
        let item = Type::Ref(stream.item.clone());
        holds_secret(family, &item) || stream_takes_secret(family, stream)
    }),
    ("only a journal keeps items to replay", |_, stream| {
        stream.kind != "journal" && stream.replay_items > 0
    }),
    (
        "a case is accepted, and its schema refuses it",
        |family, stream| has_refused_case(family, &stream.subject, &stream.cases),
    ),
];

fn is_external(planes: &[String]) -> bool {
    planes.iter().any(|plane| plane == "external")
}

fn is_read(op: &Operation) -> bool {
    op.effect == "read"
}

fn may_be_key(op: &Operation) -> bool {
    matches!(op.caller.as_str(), "key" | "any")
}

/// Whether every call says what it acts on.
fn names_resource(op: &Operation) -> bool {
    let named = op.resource.as_ref().and_then(|(arg, _)| op.args.field(arg));
    named.is_some_and(|field| field.required)
}

fn takes_secret(family: &Family, op: &Operation) -> bool {
    holds_secret(family, &Type::Object(op.args.clone()))
}

fn stream_takes_secret(family: &Family, stream: &Stream) -> bool {
    holds_secret(family, &Type::Object(stream.subject.clone()))
}

fn has_refused_case(family: &Family, args: &Object, cases: &[Case]) -> bool {
    let mut accepted = cases.iter().filter(|case| case.accepted);
    accepted.any(|case| shape::read(family, args, &case.args).is_err())
}

/// The rules `declared` breaks.
fn broken<T>(rules: &[Rule<T>], family: &Family, declared: &T) -> Vec<&'static str> {
    let broken = rules.iter().filter(|(_, breaks)| breaks(family, declared));
    broken.map(|(why, _)| *why).collect()
}

/// What a file's schema passes, and whoever reads the file would lose
/// without a word: a number that is not written whole, and a name that is
/// given and leads nowhere.
pub fn written(file: &str, value: &Value) -> Vec<String> {
    let mut problems = Vec::new();
    let mut waiting = vec![(String::new(), value)];
    while let Some((at, value)) = waiting.pop() {
        let mut say = |why: String| problems.push(format!("{file} at {at}: {why}"));
        match value {
            Value::Number(number) if number.is_f64() => {
                say(format!("{number} is written as a fraction"));
            }
            Value::Array(items) => {
                let items = items.iter().enumerate();
                waiting.extend(items.map(|(place, item)| (format!("{at}/{place}"), item)));
            }
            Value::Object(members) => {
                for name in lost_members(members) {
                    say(format!("requires {name}, and has no such property"));
                }
                for name in repeated_cases(members) {
                    say(format!("has two cases of the name {name}"));
                }
                // The arguments of a case are a call's, and no declaration.
                let is_declared = at.matches('/').count() == 2;
                let members = members.iter();
                let read = members.filter(|(name, _)| !(is_declared && *name == "cases"));
                waiting.extend(read.map(|(name, value)| (format!("{at}/{name}"), value)));
            }
            _ => {}
        }
    }
    problems.sort_unstable();
    problems
}

type Members = serde_json::Map<String, Value>;

/// What an object's schema requires and does not describe.
fn lost_members(schema: &Members) -> Vec<&str> {
    let required = schema.get("required").and_then(Value::as_array);
    let described = schema.get("properties").and_then(Value::as_object);
    let required = required.into_iter().flatten().filter_map(Value::as_str);
    required
        .filter(|name| !described.is_some_and(|it| it.contains_key(*name)))
        .collect()
}

/// The names two cases of a `oneOf` share.
fn repeated_cases(schema: &Members) -> Vec<&String> {
    let cases = schema.get("oneOf").and_then(Value::as_array);
    let cases = cases.into_iter().flatten();
    let mut seen = BTreeSet::new();
    cases
        .filter_map(|case| case["properties"].as_object()?.keys().next())
        .filter(|name| !seen.insert(*name))
        .collect()
}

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
        let held = op.answers.iter().flat_map(|(_, kind)| of_type(kind));
        let mut whys = broken(&OF_OPERATIONS, family, op);
        whys.extend(of_object(&op.args).into_iter().chain(held));
        say(&op.name, whys);
    }
    for stream in &family.streams {
        let mut whys = broken(&OF_STREAMS, family, stream);
        whys.extend(of_object(&stream.subject));
        say(&stream.name, whys);
    }
    for (name, kind) in &family.defs {
        let mut whys = of_type(kind);
        if TAKEN_TYPES.contains(&&**name) {
            whys.push("the generated code has a type of this name");
        }
        say(name, whys);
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

/// Whether an argument names an athanor: by its type, by what it is called,
/// or by what it is written like.
fn names_athanor(family: &Family, args: &Object) -> bool {
    let named = |name: Option<&str>, kind: &Type| {
        let is_named = name.is_some_and(|name| ATHANOR_NAMES.contains(&name));
        is_named
            || match kind {
                Type::Text { rust, examples, .. } => {
                    rust.as_deref() == Some(ATHANOR_TYPE)
                        || examples.iter().any(|it| it.starts_with(ATHANOR_PREFIX))
                }
                _ => false,
            }
    };
    holds(family, None, &Type::Object(args.clone()), &named)
}

fn holds_secret(family: &Family, kind: &Type) -> bool {
    holds(
        family,
        None,
        kind,
        &|_, kind| matches!(kind, Type::Object(object) if object.sealed),
    )
}

/// Whether `found` is so of `kind`, held as `name`, or of anything a value of
/// it can hold: through every reference, member, item and case.
fn holds(
    family: &Family,
    name: Option<&str>,
    kind: &Type,
    found: &dyn Fn(Option<&str>, &Type) -> bool,
) -> bool {
    let kind = family.resolved(kind);
    let within = |name: &str, kind: &Type| holds(family, Some(name), kind, found);
    found(name, kind)
        || match kind {
            Type::Object(object) => {
                let mut fields = object.fields.iter();
                fields.any(|field| within(&field.name, &field.kind))
            }
            Type::List { items, .. } => holds(family, name, items, found),
            Type::OneOf(cases) => cases.iter().any(|(name, kind)| within(name, kind)),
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

/// The faults that are there.
fn unless<const N: usize>(faults: [(bool, &'static str); N]) -> Vec<&'static str> {
    let there = faults.into_iter().filter(|(there, _)| *there);
    there.map(|(_, why)| why).collect()
}

/// Bounds no value meets, and examples outside them.
fn of_type(kind: &Type) -> Vec<&'static str> {
    match kind {
        Type::Text {
            min, max, examples, ..
        } => {
            let within = |text: &String| (*min..=*max).contains(&(text.chars().count() as u64));
            unless([
                (min > max, "minLength is past maxLength"),
                (
                    !examples.iter().all(within),
                    "an example is outside its bounds",
                ),
            ])
        }
        Type::Integer { min, max } => unless([(min > max, "minimum is past maximum")]),
        Type::List { items, min, max } => {
            let mut problems = unless([(min > max, "minItems is past maxItems")]);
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
mod tests;
