// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `catalog_digest`: what a client and a home compare before either sends
//! anything else.
//!
//! It is SHA-256 over the canonical JSON of `{"v": 1, "families": {…}}`,
//! where each family is the projection of its catalog file: every default
//! written out, and documentation taken away at the positions named here.
//! All else is the wire, and stays. A payload member that is called `words`
//! or `examples` is some object's property and no documentation, which is
//! why this walks a schema by its keywords and never by a member's name.

use prima::digest::Digest;
use prima::jcs::Inexact;
use prima::json::{Members, Value, object};

/// The version of the projection.
const VERSION: u64 = 1;

/// What of an operation is said to people alone, and what the home alone keeps.
const OPERATION_PROSE: [&str; 4] = ["summary", "words", "cases", "comes_to"];
/// What of a stream is.
const STREAM_PROSE: [&str; 2] = ["summary", "cases"];
/// The keywords of a schema that are.
const SCHEMA_PROSE: [&str; 2] = ["examples", "x-words"];

/// Why a catalog has no digest.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Undigested {
    /// `catalog.schema.json` does not say what an operation or a stream is.
    Schema,
    /// A family, or a part of one, is no object.
    Family,
    /// It holds a number that has no canonical form.
    Inexact,
}

impl From<Inexact> for Undigested {
    fn from(_: Inexact) -> Self {
        Self::Inexact
    }
}

/// The members `catalog.schema.json` gives a default, and each default.
struct Defaults {
    operation: Vec<(String, Value)>,
    stream: Vec<(String, Value)>,
}

impl Defaults {
    fn read(schema: &Value) -> Result<Self, Undigested> {
        let of = |kind: &str| -> Result<Vec<(String, Value)>, Undigested> {
            let members = schema
                .get("$defs")
                .and_then(|defs| defs.get(kind)?.get("properties")?.as_object())
                .ok_or(Undigested::Schema)?;
            let with_default = |(name, said): (&str, &Value)| {
                Some((name.to_owned(), said.get("default")?.clone()))
            };
            Ok(members.iter().filter_map(with_default).collect())
        };
        Ok(Self {
            operation: of("Operation")?,
            stream: of("Stream")?,
        })
    }
}

/// The digest of `families`, each a name and its catalog file as JSON, by
/// the defaults `schema` (`catalog.schema.json`) gives.
pub fn digest(families: &[(&str, Value)], schema: &Value) -> Result<Digest, Undigested> {
    let defaults = Defaults::read(schema)?;
    let families = families
        .iter()
        .map(|(name, family)| Ok(((*name).to_owned(), projected(family, &defaults)?)))
        .collect::<Result<Members, Undigested>>()?;
    let whole = object([
        ("v", Value::from(VERSION)),
        ("families", Value::Object(families)),
    ]);
    Ok(Digest::of_json(&whole)?)
}

/// One family's projection.
pub fn project(family: &Value, schema: &Value) -> Result<Value, Undigested> {
    projected(family, &Defaults::read(schema)?)
}

fn projected(family: &Value, defaults: &Defaults) -> Result<Value, Undigested> {
    let members = family.as_object().ok_or(Undigested::Family)?;
    let part = |(name, value): (&str, &Value)| {
        let value = match name {
            "operations" => each(value, |it| {
                declared(it, &defaults.operation, &OPERATION_PROSE, operation_part)
            })?,
            "streams" => each(value, |it| {
                declared(it, &defaults.stream, &STREAM_PROSE, stream_part)
            })?,
            "$defs" => each(value, |it| Ok(typed(it)))?,
            _ => value.clone(),
        };
        Ok((name.to_owned(), value))
    };
    let projected: Result<Members, Undigested> = members.iter().map(part).collect();
    projected.map(Value::Object)
}

/// `value`'s members, each as `then` leaves it.
fn each(
    value: &Value,
    then: impl Fn(&Value) -> Result<Value, Undigested>,
) -> Result<Value, Undigested> {
    let members = value.as_object().ok_or(Undigested::Family)?;
    let projected: Result<Members, Undigested> = members
        .iter()
        .map(|(name, value)| Ok((name.to_owned(), then(value)?)))
        .collect();
    projected.map(Value::Object)
}

/// One operation or stream: its prose gone, its defaults written out, and
/// each other member as `part` reads it.
fn declared(
    value: &Value,
    defaults: &[(String, Value)],
    prose: &[&str],
    part: impl Fn(&str, &Value) -> Result<Value, Undigested>,
) -> Result<Value, Undigested> {
    let members = value.as_object().ok_or(Undigested::Family)?;
    let mut kept: Members = members
        .iter()
        .filter(|(name, _)| !prose.contains(name))
        .map(|(name, value)| Ok((name.to_owned(), part(name, value)?)))
        .collect::<Result<_, Undigested>>()?;
    for (name, default) in defaults {
        if !kept.contains_key(name) {
            kept.insert(name.clone(), default.clone());
        }
    }
    Ok(Value::Object(kept))
}

fn operation_part(name: &str, value: &Value) -> Result<Value, Undigested> {
    match name {
        "args" => Ok(typed(value)),
        "answers" => each(value, |it| Ok(typed(it))),
        _ => Ok(value.clone()),
    }
}

fn stream_part(name: &str, value: &Value) -> Result<Value, Undigested> {
    Ok(match name {
        "subject" | "item" => typed(value),
        _ => value.clone(),
    })
}

/// One schema without what is said to people alone, and every schema in it likewise: what
/// `properties` names, `items`, and each case of `oneOf`. A keyword that
/// holds no schema is kept as it stands.
fn typed(schema: &Value) -> Value {
    let Some(members) = schema.as_object() else {
        return schema.clone();
    };
    let keyword = |(name, value): (&str, &Value)| {
        let value = match (name, value) {
            ("properties", Value::Object(properties)) => Value::Object(
                properties
                    .iter()
                    .map(|(name, value)| (name.to_owned(), typed(value)))
                    .collect(),
            ),
            ("oneOf", Value::List(cases)) => Value::List(cases.iter().map(typed).collect()),
            ("items", value) => typed(value),
            (_, value) => value.clone(),
        };
        (name.to_owned(), value)
    };
    Value::Object(
        members
            .iter()
            .filter(|(name, _)| !SCHEMA_PROSE.contains(name))
            .map(keyword)
            .collect(),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use prima::json::read;

    const SCHEMA: &str = r#"{"$defs": {
        "Operation": {"properties": {
            "summary": {}, "kernel_only": {"type": "boolean"},
            "reduces_authority": {"type": "boolean", "default": false},
            "recorded": {"type": "boolean", "default": true}}},
        "Stream": {"properties": {"lane": {}, "quiet": {"default": false}}}}}"#;

    /// A family that has a payload member of every name documentation has.
    const BASE: &str = r##"{
        "family": "note", "owner": "aqua",
        "operations": {"note.keep": {
            "summary": "Keep a note.", "effect": "write", "planes": ["external"],
            "caller": "person", "scope": "athanor", "kernel_only": false,
            "reduces_authority": false, "replay": "keyed", "door": "http",
            "args": {"type": "object", "additionalProperties": false, "required": ["words"],
                "properties": {
                    "words": {"type": "string", "maxLength": 80, "x-rust": "prima::EntryId", "examples": ["a"]},
                    "summary": {"type": "string", "maxLength": 9},
                    "way": {"type": "string", "enum": ["in"], "x-words": {"in": "In words"}},
                    "examples": {"type": "array", "maxItems": 2,
                        "items": {"type": "string", "maxLength": 5, "examples": ["b"]}},
                    "cases": {"oneOf": [
                        {"type": "object", "additionalProperties": false, "required": ["one"],
                         "properties": {"one": {"type": "string", "maxLength": 3, "examples": ["c"]}}},
                        {"type": "object", "additionalProperties": false, "required": ["two"],
                         "properties": {"two": {"type": "boolean"}}}]},
                    "document": {"x-document": {"maxBytes": 4096}},
                    "sealed": {"$ref": "#/$defs/Sealed"}}},
            "answers": {"kept": {"type": "object", "additionalProperties": false,
                "properties": {"note": {"type": "string", "maxLength": 40, "examples": ["d"]}}}},
            "cases": [{"why": "x", "args": {}, "expect": "refused"}],
            "words": {"title": "Keep", "labels": {"words": "Words"}}}},
        "streams": {"note.kept": {
            "summary": "Notes.", "lane": "interactive", "kind": "journal",
            "replay_window": {"items": 10}, "kernel_only": false,
            "subject": {"type": "object", "additionalProperties": false, "properties": {}},
            "item": {"$ref": "#/$defs/Sealed"}}},
        "$defs": {"Sealed": {"type": "object", "additionalProperties": false, "x-sealed": true,
            "properties": {"kid": {"type": "string", "maxLength": 64, "examples": ["k"]}}}}
    }"##;

    fn value(text: &str) -> Value {
        read(text.as_bytes()).unwrap()
    }

    fn digested(family: &str) -> Digest {
        digest(&[("note", value(family))], &value(SCHEMA)).unwrap()
    }

    /// The base with `from`, which it holds once, as `to`.
    fn edited(from: &str, to: &str) -> String {
        assert_eq!(BASE.matches(from).count(), 1, "{from}");
        BASE.replacen(from, to, 1)
    }

    #[test]
    fn what_is_said_to_people_keeps_the_digest() {
        let base = digested(BASE);
        for (why, family) in [
            ("a summary", edited("Keep a note.", "Keeps a note")),
            ("a stream's summary", edited("Notes.", "All notes.")),
            (
                "a title",
                edited(r#""title": "Keep""#, r#""title": "Save""#),
            ),
            (
                "a label",
                edited(r#""words": "Words""#, r#""words": "Text""#),
            ),
            ("its cases", edited(r#""why": "x""#, r#""why": "y""#)),
            (
                "an example of a member called words",
                edited(r#"["a"]"#, r#"["z"]"#),
            ),
            (
                "what a person is shown for a value",
                edited(r#", "x-words": {"in": "In words"}"#, ""),
            ),
            ("an example in a list", edited(r#"["b"]"#, r#"["z"]"#)),
            ("an example in a case", edited(r#"["c"]"#, r#"["z"]"#)),
            (
                "an example in an answer",
                edited(r#"["d"]"#, r#"["z", "y"]"#),
            ),
            (
                "an example in a definition",
                edited(r#", "examples": ["k"]"#, ""),
            ),
            (
                "a default left out",
                edited(r#""reduces_authority": false, "#, ""),
            ),
            (
                "a default written out",
                edited(
                    r#""replay": "keyed""#,
                    r#""recorded": true, "replay": "keyed""#,
                ),
            ),
            (
                "members in another order",
                edited(
                    r#""family": "note", "owner": "aqua""#,
                    r#""owner": "aqua", "family": "note""#,
                ),
            ),
        ] {
            assert_eq!(digested(&family), base, "{why}");
        }
    }

    #[test]
    fn what_is_on_the_wire_changes_it() {
        let base = digested(BASE);
        for (why, family) in [
            (
                "the type of a member called words",
                edited(
                    r#""words": {"type": "string""#,
                    r#""words": {"type": "integer""#,
                ),
            ),
            (
                "a member called summary",
                edited(r#""summary": {"type": "string", "maxLength": 9},"#, ""),
            ),
            (
                "a member called examples",
                edited(r#""maxItems": 2"#, r#""maxItems": 3"#),
            ),
            (
                "a member called cases",
                edited(
                    r#""two": {"type": "boolean"}"#,
                    r#""two": {"type": "string", "maxLength": 1}"#,
                ),
            ),
            ("a document's limit", edited("4096", "8192")),
            ("x-sealed", edited(r#""x-sealed": true,"#, "")),
            ("x-rust", edited(r#""x-rust": "prima::EntryId","#, "")),
            ("door", edited(r#", "door": "http""#, "")),
            (
                "kernel_only",
                edited(
                    r#""kernel_only": false,
            "reduces_authority""#,
                    r#""kernel_only": true,
            "reduces_authority""#,
                ),
            ),
            (
                "reduces_authority",
                edited(
                    r#""reduces_authority": false"#,
                    r#""reduces_authority": true"#,
                ),
            ),
            ("replay", edited(r#""keyed""#, r#""never""#)),
            (
                "a bound",
                edited(r#""maxLength": 80"#, r#""maxLength": 81"#),
            ),
            (
                "what is required",
                edited(r#""required": ["words"]"#, r#""required": []"#),
            ),
            (
                "one of a few values",
                edited(r#""enum": ["in"]"#, r#""enum": ["out"]"#),
            ),
            ("a stream's lane", edited("interactive", "bulk")),
            (
                "a stream's window",
                edited(r#""items": 10"#, r#""items": 11"#),
            ),
            (
                "an owner",
                edited(r#""owner": "aqua""#, r#""owner": "opus""#),
            ),
        ] {
            assert_ne!(digested(&family), base, "{why}");
        }
    }

    #[test]
    fn a_projection_is_the_family_without_its_prose() {
        let projected = project(&value(BASE), &value(SCHEMA)).unwrap();
        let operation = projected
            .get("operations")
            .unwrap()
            .get("note.keep")
            .unwrap();
        for prose in OPERATION_PROSE {
            assert!(operation.get(prose).is_none(), "{prose}");
        }
        assert_eq!(
            operation.get("recorded").and_then(Value::as_bool),
            Some(true)
        );
        assert_eq!(
            operation.get("reduces_authority").and_then(Value::as_bool),
            Some(false)
        );
        let properties = operation.get("args").unwrap().get("properties").unwrap();
        for payload in ["words", "summary", "examples", "cases"] {
            assert!(properties.get(payload).is_some(), "{payload}");
        }
        assert!(properties.get("words").unwrap().get("examples").is_none());
        // One that has no default is never added.
        assert!(operation.get("fresh").is_none());
        // A projection is its own.
        assert_eq!(project(&projected, &value(SCHEMA)).unwrap(), projected);
    }

    #[test]
    fn a_family_is_known_by_its_name() {
        let schema = value(SCHEMA);
        let one = digest(&[("note", value(BASE))], &schema).unwrap();
        assert_ne!(digest(&[("memo", value(BASE))], &schema).unwrap(), one);
        assert_ne!(digest(&[], &schema).unwrap(), one);
        assert_eq!(
            digest(&[("note", Value::Null)], &schema),
            Err(Undigested::Family)
        );
        assert_eq!(digest(&[], &Value::Null), Err(Undigested::Schema));
    }
}
