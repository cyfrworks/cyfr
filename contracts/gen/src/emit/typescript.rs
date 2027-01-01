// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `web/prism/app/src/gen/<family>.ts` and
//! `web/prism/kernel/src/gen/allow/<family>.ts`.
//!
//! The application is given what it may ask for. An operation or a stream
//! that is the kernel's alone is in neither, and nor is one that a run or a
//! turn calls and no screen does.

use std::collections::{BTreeMap, BTreeSet};

use serde_json::{Value, json};

use crate::model::{Family, Object, Type, pascal};

/// `text` in a comment, which nothing in it ends.
fn comment(text: &str) -> String {
    format!("/** {} */", text.replace("*/", "*\\/"))
}

/// Every operation of `family` that a turn of a person's Aqua may call: what
/// it is to them, and whether they are asked before it is done.
fn turns(family: &Family) -> BTreeMap<&str, Value> {
    let operations = family.operations.iter();
    let of_turns = operations.filter_map(|op| Some((op, op.turn_card.as_ref()?)));
    of_turns
        .map(|(op, turn_card)| {
            let said = json!({ "title": op.words.title, "summary": op.summary, "effect": op.effect, "card": turn_card });
            (&*op.name, said)
        })
        .collect()
}

/// Whether the kernel sends the application's own call of it.
fn is_forwarded(kernel_only: bool, planes: &[String]) -> bool {
    !kernel_only && planes.iter().any(|plane| plane == "external")
}

pub fn allow(family: &Family) -> String {
    let operations: Vec<&str> = family
        .operations
        .iter()
        .filter(|op| is_forwarded(op.kernel_only, &op.planes))
        .map(|op| &*op.name)
        .collect();
    let streams: Vec<&str> = family
        .streams
        .iter()
        .filter(|it| is_forwarded(it.kernel_only, &it.planes))
        .map(|it| &*it.name)
        .collect();
    let http: Vec<&str> = family
        .operations
        .iter()
        .filter(|op| is_forwarded(op.kernel_only, &op.planes) && op.is_http_alone())
        .map(|op| &*op.name)
        .collect();
    // What a family has none of it says nothing of: the kernel is weighed.
    let list = |name: &str, says: String, names: &[&str]| match names {
        [] => String::new(),
        _ => format!(
            "/** {says} */\nexport const {name}: readonly string[] = {};\n",
            json!(names)
        ),
    };
    let forwarded = format!(
        "What the kernel forwards for the application, of `{}`.",
        family.name
    );
    let by_http =
        "Those of them that the home takes at HTTP's door alone: none goes over the socket.";
    let read = "The streams the application may read.";
    let lists = [
        list("operations", forwarded, &operations),
        list("http", by_http.to_owned(), &http),
        list("streams", read.to_owned(), &streams),
    ]
    .concat();
    let header = super::family_header(family);
    if lists.is_empty() {
        // A module all the same.
        return format!("{header}\nexport {{}};\n");
    }
    format!("{header}\n{lists}")
}

pub fn app(family: &Family) -> String {
    let mut out = super::family_header(family);
    let operations: Vec<_> = family
        .operations
        .iter()
        .filter(|op| is_forwarded(op.kernel_only, &op.planes))
        .collect();
    let streams: Vec<_> = family
        .streams
        .iter()
        .filter(|it| is_forwarded(it.kernel_only, &it.planes))
        .collect();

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
        out += &format!("\n{}\n", comment(&op.summary));
        out += &interface(&format!("{name}Args"), &op.args, &mut used);
        if let Some(rule) = &op.args.message_content {
            let predicate = format!("{}{}HasWords", name[..1].to_ascii_lowercase(), &name[1..]);
            out += &format!(
                "const {predicate}Pattern = new RegExp({}, \"u\");\nexport const {predicate} = (text: string): boolean => {predicate}Pattern.test(text);\n",
                json!(rule.words_pattern())
            );
        }
        out += &format!("export type {name}Answer = {};\n", answers.join(" | "));
        if !op.refuses.is_empty() {
            let reasons: Vec<String> = op.refuses.iter().map(|it| format!("{it:?}")).collect();
            out += &format!("export type {name}Refusal = {};\n", reasons.join(" | "));
        }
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
        out += &format!("\n{}\n", comment(&stream.summary));
        out += &interface(&format!("{name}Subject"), &stream.subject, &mut used);
        feed_types += &format!(
            "  {:?}: {{ subject: {name}Subject; item: {} }};\n",
            stream.name,
            inline(&stream.sent(), &mut used)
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
    out += &format!(
        "\n/** What your Aqua may do of `{}`, and whether you are asked first: `none` asks nothing, `scoped` may be allowed once or for good within what its card says, and `once_only` is asked every time. */\n\
         export const turns = {} as const;\n",
        family.name,
        literal(&json!(turns(family)))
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
            Type::Object(object) => format!("\n{}", interface(&name, object, &mut used)),
            _ => format!("\nexport type {name} = {};\n", inline(kind, &mut used)),
        };
        written.insert(name, text);
        waiting.extend(used);
    }
    written.into_values().collect()
}

/// `object` as a type of its own. One of no members holds none: an empty
/// interface would take anything.
fn interface(name: &str, object: &Object, used: &mut BTreeSet<String>) -> String {
    if object.fields.is_empty() {
        return format!("export type {name} = Record<string, never>;\n");
    }
    let fields: Vec<String> = object
        .fields
        .iter()
        .map(|field| {
            let mark = if field.required { "" } else { "?" };
            format!("  {}{mark}: {};\n", field.name, inline(&field.kind, used))
        })
        .collect();
    format!("export interface {name} {{\n{}}}\n", fields.concat())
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
        Type::Enum { values, .. } => values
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
