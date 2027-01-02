// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `contracts/generated/conformance/<family>.json`: for each operation, a
//! call that is well formed, one that breaks each rule its schema states,
//! those its family wrote by hand, and each answer at its least and its most.
//!
//! What breaks a shape that several places name is told where it is met first.
//! Each of the others holds one that has all it may, and no text.
//!
//! A long text is written `{"$repeat": [text, times]}`, and a list of one
//! item many times `{"$repeat": [[item], times]}`.

use std::collections::BTreeSet;

use serde_json::{Map, Value, json};

use crate::emit::{json_comment, json_text};
use crate::model::{Case, Family, Object, Type};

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
            let calls = cases(family, &op.args, &op.cases);
            let mut calls = json!({ "calls": calls, "answers": answers });
            if !op.refuses.is_empty() {
                calls["refuses"] = json!(op.refuses);
            }
            (op.name.clone(), calls)
        })
        .collect();
    let streams: Map<String, Value> = family
        .streams
        .iter()
        .map(|stream| {
            let item = Type::Ref(stream.item.clone());
            let sent = |size, refresh| {
                let item = sample(family, &item, size);
                match stream.is_projection() {
                    true => json!({ "item": { "refresh": refresh, "data": item } }),
                    false => item,
                }
            };
            let items = json!({
                "least": sent(Size::Least, false),
                "most": sent(Size::Most, true),
            });
            let subjects = cases(family, &stream.subject, &stream.cases);
            let value = json!({ "subjects": subjects, "items": items });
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

/// A value that is or is not one of a type, and what it is.
struct Edge {
    why: String,
    value: Value,
    accepted: bool,
}

impl Edge {
    fn new(why: impl Into<String>, value: Value, accepted: bool) -> Self {
        Self {
            why: why.into(),
            value,
            accepted,
        }
    }

    /// The same inside `name`, whose holder `hold` makes around it.
    fn within(self, name: &str, hold: impl Fn(Value) -> Value) -> Self {
        Self {
            why: format!("{name} {}", self.why),
            value: hold(self.value),
            accepted: self.accepted,
        }
    }
}

/// The shapes of one call that were told of, by their names.
type Told<'f> = BTreeSet<&'f str>;

fn cases(family: &Family, args: &Object, by_hand: &[Case]) -> Vec<Value> {
    let whole = [
        Edge::new("well formed", object(family, args, Size::Least), true),
        Edge::new(
            "every argument at its most",
            object(family, args, Size::Most),
            true,
        ),
    ];
    let by_hand = by_hand
        .iter()
        .map(|case| Edge::new(&*case.why, case.args.clone(), case.accepted));
    whole
        .into_iter()
        .chain(of_object(family, args, &mut Told::new()))
        .chain(by_hand)
        .map(|edge| {
            let accepted = edge.accepted
                && args
                    .message_content
                    .as_ref()
                    .is_none_or(|rule| rule.holds(&crate::stub_home::spelled(&edge.value)));
            let expect = if accepted { "accepted" } else { "refused" };
            json!({ "why": edge.why, "args": edge.value, "expect": expect })
        })
        .collect()
}

/// What breaks one rule of an object, and what of each member does.
fn of_object<'f>(family: &'f Family, object: &'f Object, told: &mut Told<'f>) -> Vec<Edge> {
    let least = self::object(family, object, Size::Least);
    let places = object.fields.iter();
    let places: Vec<Value> = places
        .map(|field| sample(family, &field.kind, Size::Most))
        .collect();
    let mut edges = vec![
        Edge::new(
            "with a member it does not have",
            with(&least, "x_unknown", json!(1)),
            false,
        ),
        // Every member is there and each is what it may be: a list all the
        // same.
        Edge::new("as a list of its members", json!(places), false),
    ];
    for field in &object.fields {
        let name = &field.name;
        edges.push(Edge::new(
            format!("{name} left out"),
            without(&least, name),
            !field.required,
        ));
        edges.push(Edge::new(
            format!("{name} null"),
            with(&least, name, Value::Null),
            false,
        ));
        edges.extend(
            edges_of(family, &field.kind, told)
                .into_iter()
                .map(|edge| edge.within(name, |value| with(&least, name, value))),
        );
    }
    edges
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

/// Values at and past the bounds of `kind`, and of whatever it holds.
fn edges_of<'f>(family: &'f Family, kind: &'f Type, told: &mut Told<'f>) -> Vec<Edge> {
    let refused = |why: &str, value: Value| Edge::new(why, value, false);
    let is = family.resolved(kind);
    if let (Type::Ref(name), Type::Object(_) | Type::OneOf(_)) = (kind, is)
        && !told.insert(name)
    {
        let mut edges = populated(family, kind);
        edges.push(refused("a text", json!("x")));
        return edges;
    }
    match is {
        Type::Text {
            min,
            max,
            examples,
            rust,
            is_base64url,
        } => {
            let mut edges = vec![
                Edge::new("empty", json!(""), *min == 0 && rust.is_none()),
                refused("one character past its most", repeat("a", max + 1)),
            ];
            if let Some(example) = examples.first() {
                // What it is written like, and too long.
                let more = (max + 1).saturating_sub(example.chars().count() as u64);
                let longer = format!("{example}{}", "a".repeat(to_usize(more)));
                edges.push(refused(
                    "its example drawn out past its most",
                    json!(longer),
                ));
                // Prima's own types read what they write and nothing else.
                if rust.is_some() {
                    edges.push(refused("of another kind", json!("x")));
                }
            } else {
                edges.push(Edge::new("at its most", repeat("a", *max), true));
            }
            if *is_base64url {
                let other = format!("{}+", "a".repeat(to_usize(min.saturating_sub(1))));
                edges.push(refused(
                    "a character bytes are not written in",
                    json!(other),
                ));
            }
            edges.push(refused("a number", json!(1)));
            edges
        }
        Type::Enum { values, .. } => vec![
            refused("empty", json!("")),
            refused("none of its words", json!("x_other")),
            refused("an object of its word", json!({ &values[0]: null })),
        ],
        Type::Integer { min, max, .. } => {
            // Of so large a number as some may be, no half is written.
            let half = *min as f64 + 0.5;
            let half = if half.fract() == 0.0 { 0.5 } else { half };
            vec![
                refused("one below its least", json!(min - 1)),
                refused("one past its most", json!(max + 1)),
                refused("a fraction", json!(half)),
                refused("a text", json!(min.to_string())),
            ]
        }
        Type::Boolean => vec![refused("a text", json!("true"))],
        Type::List { items, min, max } => {
            let item = sample(family, items, Size::Least);
            let mut edges = vec![
                Edge::new("empty", json!([]), *min == 0),
                refused(
                    "one item past its most",
                    json!({ "$repeat": [[item], max + 1] }),
                ),
                refused("an object", json!({})),
            ];
            // One item of the least there may be is wrong.
            let others = to_usize(min.saturating_sub(1));
            edges.extend(edges_of(family, items, told).into_iter().map(|edge| {
                edge.within("with an item", |value| {
                    let mut listed = vec![item.clone(); others];
                    listed.push(value);
                    json!(listed)
                })
            }));
            edges
        }
        Type::Object(object) => {
            let mut edges = of_object(family, object, told);
            edges.push(refused("a text", json!("x")));
            edges
        }
        Type::OneOf(cases) => {
            let sampled =
                |(name, kind): &(String, Type)| (name.clone(), sample(family, kind, Size::Least));
            let mut edges = vec![
                refused("empty", json!({})),
                refused("none of its cases", json!({ "x_other": {} })),
            ];
            if let [first, second, ..] = &cases[..] {
                let both = Map::from_iter([sampled(first), sampled(second)]);
                edges.push(refused("two of its cases", both.into()));
            }
            edges.extend(populated(family, is));
            for (name, kind) in cases {
                edges.push(refused("a case by its name alone", json!(name)));
                edges.extend(
                    edges_of(family, kind, told)
                        .into_iter()
                        .map(|edge| edge.within(name, |value| json!({ name: value }))),
                );
            }
            edges
        }
        Type::Document { max_bytes } => vec![
            refused("a text", json!("{}")),
            refused("a list", json!([])),
            refused(
                "a member given its most",
                json!({ "a": repeat("a", *max_bytes) }),
            ),
        ],
        Type::Ref(_) => unreachable!("a resolved type is no reference"),
    }
}

/// `kind` with all it may have, and each of its cases so where it has some.
fn populated(family: &Family, kind: &Type) -> Vec<Edge> {
    let whole = |value| Edge::new("with all it may have", value, true);
    match family.resolved(kind) {
        Type::OneOf(cases) => cases
            .iter()
            .map(|(name, held)| {
                whole(sample(family, held, Size::Most)).within(name, |value| json!({ name: value }))
            })
            .collect(),
        kind => vec![whole(sample(family, kind, Size::Most))],
    }
}

/// A count of a contract's, which its schema bounds.
fn to_usize(count: u64) -> usize {
    usize::try_from(count).unwrap_or(usize::MAX)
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
    let mut members: Map<String, Value> = fields
        .map(|field| (field.name.clone(), sample(family, &field.kind, size)))
        .collect();
    if !whole
        && let Some(rule) = &object.message_content
        && members
            .get(&rule.words)
            .and_then(Value::as_str)
            .is_some_and(|text| !rule.has_words(text))
    {
        members.insert(rule.words.clone(), json!("a"));
    }
    Value::Object(members)
}

fn sample(family: &Family, kind: &Type, size: Size) -> Value {
    match (family.resolved(kind), size) {
        (Type::Text { examples, .. }, _) if !examples.is_empty() => json!(examples[0]),
        (Type::Text { min, .. }, Size::Least) => repeat("a", *min),
        (Type::Text { max, .. }, Size::Most) => repeat("a", *max),
        (Type::Enum { values, .. }, Size::Least) => json!(values.first()),
        (Type::Enum { values, .. }, Size::Most) => json!(values.last()),
        (
            Type::Integer {
                example: Some(example),
                ..
            },
            _,
        ) => json!(example),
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
