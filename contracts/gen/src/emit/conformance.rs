// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `contracts/generated/conformance/<family>.json`: for each operation, a
//! call that is well formed, one that breaks each rule its schema states,
//! and each answer at its least and its most.
//!
//! A long text is written `{"$repeat": [text, times]}`, and a list of one
//! item many times `{"$repeat": [[item], times]}`.

use serde_json::{Map, Value, json};

use crate::emit::{json_comment, json_text};
use crate::model::{Family, Object, Type};

const HOLDS: &str = "Each call is made through every surface that offers the operation. \
    `accepted` reads the arguments, and `refused` answers invalid_argument before a handler \
    is reached. {\"$repeat\": [what, times]} is `what` that many times over.";

/// The longest text written out whole.
const WRITTEN_OUT: u64 = 256;

/// Which size of a value.
#[derive(Clone, Copy)]
enum Size {
    Least,
    Most,
}

pub fn fragment(family: &Family) -> String {
    let operations: Map<String, Value> = family
        .operations
        .iter()
        .map(|op| {
            let answers: Map<String, Value> = op
                .answers
                .iter()
                .map(|(case, kind)| {
                    let sized = |size| json!({ case: sample(family, kind, size) });
                    let value = json!({ "least": sized(Size::Least), "most": sized(Size::Most) });
                    (case.clone(), value)
                })
                .collect();
            let calls = json!({ "calls": cases(family, &op.args), "answers": answers });
            (op.name.clone(), calls)
        })
        .collect();
    let streams: Map<String, Value> = family
        .streams
        .iter()
        .map(|stream| {
            let item = Type::Ref(stream.item.clone());
            let items = json!({
                "least": sample(family, &item, Size::Least),
                "most": sample(family, &item, Size::Most),
            });
            let value = json!({ "subjects": cases(family, &stream.subject), "items": items });
            (stream.name.clone(), value)
        })
        .collect();
    json_text(&json!({
        "$comment": json_comment(family, HOLDS),
        "family": family.name,
        "operations": operations,
        "streams": streams,
    }))
}

fn cases(family: &Family, args: &Object) -> Vec<Value> {
    let least = object(family, args, Size::Least);
    let mut cases = vec![
        json!({ "why": "well formed", "args": least, "expect": "accepted" }),
        json!({
            "why": "every argument at its most",
            "args": object(family, args, Size::Most),
            "expect": "accepted"
        }),
        json!({ "why": "an argument it does not have", "args": with(&least, "x_unknown", json!(1)), "expect": "refused" }),
    ];
    for field in &args.fields {
        let name = &field.name;
        let mut say = |why: String, args: Value, accepted: bool| {
            let expect = if accepted { "accepted" } else { "refused" };
            cases.push(json!({ "why": why, "args": args, "expect": expect }));
        };
        say(
            format!("{name} left out"),
            without(&least, name),
            !field.required,
        );
        say(
            format!("{name} null"),
            with(&least, name, Value::Null),
            false,
        );
        for (why, value, accepted) in edges(family, &field.kind) {
            say(format!("{name} {why}"), with(&least, name, value), accepted);
        }
    }
    cases
}

fn with(args: &Value, name: &str, value: Value) -> Value {
    let mut args = args.clone();
    args[name] = value;
    args
}

fn without(args: &Value, name: &str) -> Value {
    let mut args = args.clone();
    if let Some(args) = args.as_object_mut() {
        args.remove(name);
    }
    args
}

/// Values at and past the bounds of `kind`.
fn edges(family: &Family, kind: &Type) -> Vec<(&'static str, Value, bool)> {
    match family.resolved(kind) {
        // What Prima reads is of one length.
        Type::Text { rust: Some(_), .. } => {
            vec![
                ("empty", json!(""), false),
                ("of another kind", json!("x"), false),
            ]
        }
        Type::Text {
            min, max, examples, ..
        } => {
            let mut edges = vec![
                ("empty", json!(""), *min == 0),
                ("one character past its most", repeat("a", max + 1), false),
            ];
            if examples.is_empty() {
                edges.push(("at its most", repeat("a", *max), true));
            }
            edges
        }
        Type::Enum(_) => vec![
            ("empty", json!(""), false),
            ("none of its words", json!("x_other"), false),
        ],
        Type::Integer { min, max } => vec![
            ("one below its least", json!(min - 1), false),
            ("one past its most", json!(max + 1), false),
            ("a fraction", json!(*min as f64 + 0.5), false),
        ],
        Type::Boolean => vec![("a text", json!("true"), false)],
        Type::List { items, min, max } => {
            let item = sample(family, items, Size::Least);
            vec![
                ("empty", json!([]), *min == 0),
                (
                    "one item past its most",
                    json!({ "$repeat": [[item], max + 1] }),
                    false,
                ),
            ]
        }
        Type::Object(_) | Type::OneOf(_) => vec![("empty", json!({}), false)],
        Type::Document { .. } => {
            vec![("a text", json!("{}"), false), ("a list", json!([]), false)]
        }
        Type::Ref(_) => unreachable!("a resolved type is no reference"),
    }
}

fn repeat(text: &str, times: u64) -> Value {
    match usize::try_from(times) {
        Ok(times) if times as u64 <= WRITTEN_OUT => json!(text.repeat(times)),
        _ => json!({ "$repeat": [text, times] }),
    }
}

fn object(family: &Family, object: &Object, size: Size) -> Value {
    let whole = matches!(size, Size::Most);
    let fields = object.fields.iter().filter(|field| field.required || whole);
    let members: Map<String, Value> = fields
        .map(|field| (field.name.clone(), sample(family, &field.kind, size)))
        .collect();
    Value::Object(members)
}

fn sample(family: &Family, kind: &Type, size: Size) -> Value {
    match (family.resolved(kind), size) {
        (Type::Text { examples, .. }, _) if !examples.is_empty() => json!(examples[0]),
        (Type::Text { min, .. }, Size::Least) => repeat("a", *min),
        (Type::Text { max, .. }, Size::Most) => repeat("a", *max),
        (Type::Enum(values), Size::Least) => json!(values.first()),
        (Type::Enum(values), Size::Most) => json!(values.last()),
        (Type::Integer { min, .. }, Size::Least) => json!(min),
        (Type::Integer { max, .. }, Size::Most) => json!(max),
        (Type::Boolean, size) => json!(matches!(size, Size::Most)),
        (Type::List { items, min, .. }, Size::Least) => {
            json!(
                (0..*min)
                    .map(|_| sample(family, items, size))
                    .collect::<Vec<_>>()
            )
        }
        (Type::List { items, max, .. }, Size::Most) => {
            json!({ "$repeat": [[sample(family, items, size)], max] })
        }
        (Type::Object(inner), size) => object(family, inner, size),
        (Type::Document { .. }, _) => json!({}),
        // Each case is named once, by the least and the most.
        (Type::OneOf(cases), Size::Least) => case(family, cases.first(), size),
        (Type::OneOf(cases), Size::Most) => case(family, cases.last(), size),
        (Type::Ref(_), _) => unreachable!("a resolved type is no reference"),
    }
}

fn case(family: &Family, case: Option<&(String, Type)>, size: Size) -> Value {
    match case {
        Some((name, kind)) => json!({ name: sample(family, kind, size) }),
        None => Value::Null,
    }
}
