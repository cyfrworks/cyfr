// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `web/prism/app/src/gen/<family>.ts` and
//! `web/prism/kernel/src/gen/allow/<family>.ts`.
//!
//! The application is given what it may ask for. An operation or a stream
//! that is the kernel's alone is in neither.

use std::collections::{BTreeMap, BTreeSet};

use serde_json::{Value, json};

use crate::model::{Family, Object, Type, pascal};

pub fn allow(family: &Family) -> String {
    let operations: Vec<&str> = family
        .operations
        .iter()
        .filter(|op| !op.kernel_only)
        .map(|op| &*op.name)
        .collect();
    let streams: Vec<&str> = family
        .streams
        .iter()
        .filter(|it| !it.kernel_only)
        .map(|it| &*it.name)
        .collect();
    format!(
        "{}\n/** What the kernel forwards for a frame, of `{}`. */\n\
         export const operations: readonly string[] = {};\n\
         export const streams: readonly string[] = {};\n",
        super::header(family),
        family.name,
        json!(operations),
        json!(streams),
    )
}

pub fn app(family: &Family) -> String {
    let mut out = super::header(family);
    let operations: Vec<_> = family
        .operations
        .iter()
        .filter(|op| !op.kernel_only)
        .collect();
    let streams: Vec<_> = family.streams.iter().filter(|it| !it.kernel_only).collect();

    let mut used = BTreeSet::new();
    let (mut calls, mut feeds) = (BTreeMap::new(), BTreeMap::new());
    let (mut call_types, mut feed_types) = (String::new(), String::new());
    for op in &operations {
        let name = pascal(&op.name);
        let answers: Vec<String> = op
            .answers
            .iter()
            .map(|(case, kind)| format!("{{ {case}: {} }}", inline(kind, &mut used)))
            .collect();
        out += &format!("\n/** {} */\n", op.summary);
        out += &format!(
            "export interface {name}Args {}\n",
            block(&op.args, &mut used)
        );
        out += &format!("export type {name}Answer = {};\n", answers.join(" | "));
        call_types += &format!(
            "  {:?}: {{ args: {name}Args; answer: {name}Answer }};\n",
            op.name
        );
        let words = json!({
            "title": op.words.title, "sentence": op.words.sentence, "labels": op.words.labels
        });
        let mut said = json!({ "replay": op.replay, "words": words });
        if op.words.sentence.is_none() {
            said["words"]
                .as_object_mut()
                .map(|words| words.remove("sentence"));
        }
        calls.insert(&op.name, said);
    }
    for stream in &streams {
        let name = pascal(&stream.name);
        out += &format!("\n/** {} */\n", stream.summary);
        out += &format!(
            "export interface {name}Subject {}\n",
            block(&stream.subject, &mut used)
        );
        used.insert(stream.item.clone());
        feed_types += &format!(
            "  {:?}: {{ subject: {name}Subject; item: {} }};\n",
            stream.name, stream.item
        );
        feeds.insert(
            &stream.name,
            json!({ "lane": stream.lane, "kind": stream.kind }),
        );
    }
    out += &defs(family, used);
    out += &format!("\nexport interface Operations {{\n{call_types}}}\n");
    out += &format!("\nexport interface Streams {{\n{feed_types}}}\n");
    out += &format!(
        "\nexport const operations = {} as const;\n",
        literal(&json!(calls))
    );
    out += &format!(
        "\nexport const streams = {} as const;\n",
        literal(&json!(feeds))
    );
    out
}

/// The types in use, and those they use.
fn defs(family: &Family, mut waiting: BTreeSet<String>) -> String {
    let mut written = BTreeMap::new();
    while let Some(name) = waiting.pop_first() {
        if written.contains_key(&name) {
            continue;
        }
        let mut used = BTreeSet::new();
        let kind = family.def(&name);
        let text = match kind {
            Type::Object(object) => {
                format!("\nexport interface {name} {}\n", block(object, &mut used))
            }
            _ => format!("\nexport type {name} = {};\n", inline(kind, &mut used)),
        };
        written.insert(name, text);
        waiting.extend(used);
    }
    written.into_values().collect()
}

fn block(object: &Object, used: &mut BTreeSet<String>) -> String {
    if object.fields.is_empty() {
        return "{}".to_owned();
    }
    let fields: Vec<String> = object
        .fields
        .iter()
        .map(|field| {
            let mark = if field.required { "" } else { "?" };
            format!("  {}{mark}: {};\n", field.name, inline(&field.kind, used))
        })
        .collect();
    format!("{{\n{}}}", fields.concat())
}

fn inline(kind: &Type, used: &mut BTreeSet<String>) -> String {
    match kind {
        Type::Ref(name) => {
            used.insert(name.clone());
            name.clone()
        }
        Type::Object(object) if object.fields.is_empty() => "Record<string, never>".to_owned(),
        Type::Object(object) => {
            let field = |field: &crate::model::Field| {
                let mark = if field.required { "" } else { "?" };
                format!("{}{mark}: {}", field.name, inline(&field.kind, used))
            };
            let fields: Vec<String> = object.fields.iter().map(field).collect();
            format!("{{ {} }}", fields.join("; "))
        }
        Type::Text { .. } => "string".to_owned(),
        Type::Enum(values) => values
            .iter()
            .map(|value| format!("{value:?}"))
            .collect::<Vec<_>>()
            .join(" | "),
        Type::Integer { .. } => "number".to_owned(),
        Type::Boolean => "boolean".to_owned(),
        Type::Document { .. } => "Record<string, unknown>".to_owned(),
        Type::List { items, .. } => format!("Array<{}>", inline(items, used)),
        Type::OneOf(cases) => cases
            .iter()
            .map(|(case, kind)| format!("{{ {case}: {} }}", inline(kind, used)))
            .collect::<Vec<_>>()
            .join(" | "),
    }
}

fn literal(value: &Value) -> String {
    format!("{value:#}")
}
