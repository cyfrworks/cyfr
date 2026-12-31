// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The type of a value a canvas reads, as its manifest declares one: an
//! object of its `type`, that type's own members and `nullable`.
//!
//! `contracts/vectors/canvas_shape.json` holds what reads and what does not.

use prima::json::{Members, Value};

const MAX_DEPTH: usize = 8;
const STRING_MAX: (u64, u64) = (256, 4_096);
const LIST_MAX: (u64, u64) = (100, 1_000);
const ENUM_VALUES: usize = 64;
const ENUM_VALUE_CHARS: usize = 256;
const FIELDS: usize = 64;
const NAME_CHARS: usize = 64;

/// Where a shape is not one, as a JSON Pointer, and in which way.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Misshapen {
    pub(crate) path: String,
    pub(crate) reason: &'static str,
}

fn wrong<T>(path: &str, reason: &'static str) -> Result<T, Misshapen> {
    Err(Misshapen {
        path: path.to_owned(),
        reason,
    })
}

fn child(path: &str, name: &str) -> String {
    format!("{path}/{}", name.replace('~', "~0").replace('/', "~1"))
}

/// The names of `members`, least first: the first that is wrong is the same
/// however they were written.
fn sorted(members: &Members) -> Vec<&str> {
    let mut names: Vec<_> = members.names().collect();
    names.sort_unstable();
    names
}

fn is_name(name: &str) -> bool {
    (1..=NAME_CHARS).contains(&name.chars().count()) && !name.chars().any(char::is_control)
}

/// `shape` with every default written, so that two spellings of one shape
/// are one document.
pub(crate) fn normal(shape: &Value) -> Result<Value, Misshapen> {
    node(shape, "", 1)
}

fn node(shape: &Value, path: &str, depth: usize) -> Result<Value, Misshapen> {
    if depth > MAX_DEPTH {
        return wrong(path, "depth");
    }
    let Some(shape) = shape.as_object() else {
        return wrong(path, "type");
    };
    let kind = shape.get("type").and_then(Value::as_text);
    let known: &[&str] = match kind {
        Some("string") => &["max"],
        Some("number" | "integer" | "boolean" | "time" | "json") => &[],
        Some("enum") => &["values", "labels"],
        Some("list") => &["of", "max"],
        Some("object") => &["fields", "required"],
        _ => return wrong(&child(path, "type"), "unknown_type"),
    };
    let unknown = sorted(shape)
        .into_iter()
        .find(|name| !["type", "nullable"].contains(name) && !known.contains(name));
    if let Some(name) = unknown {
        return wrong(&child(path, name), "unknown_key");
    }
    let nullable = match shape.get("nullable") {
        None => false,
        Some(value) => match value.as_bool() {
            Some(nullable) => nullable,
            None => return wrong(&child(path, "nullable"), "type"),
        },
    };
    let mut normal = Members::new();
    normal.insert("type".to_owned(), kind.unwrap_or_default().into());
    normal.insert("nullable".to_owned(), Value::Bool(nullable));
    match kind {
        Some("string") => {
            normal.insert("max".to_owned(), bound(shape, STRING_MAX, path)?);
        }
        Some("list") => {
            normal.insert("max".to_owned(), bound(shape, LIST_MAX, path)?);
            let of = child(path, "of");
            let Some(item) = shape.get("of") else {
                return wrong(&of, "required");
            };
            normal.insert("of".to_owned(), node(item, &of, depth + 1)?);
        }
        Some("enum") => {
            let values = values(shape.get("values"), &child(path, "values"))?;
            if let Some(said) = shape.get("labels") {
                labels(said, &values, &child(path, "labels"))?;
                normal.insert("labels".to_owned(), said.clone());
            }
            let values = values.into_iter().map(Value::from).collect();
            normal.insert("values".to_owned(), Value::List(values));
        }
        Some("object") => {
            let at = child(path, "fields");
            let Some(held) = shape.get("fields") else {
                return wrong(&at, "required");
            };
            let Some(held) = held.as_object() else {
                return wrong(&at, "type");
            };
            if held.len() > FIELDS {
                return wrong(&at, "range");
            }
            let names = sorted(held);
            if let Some(name) = names.iter().find(|name| !is_name(name)) {
                return wrong(&child(&at, name), "name");
            }
            let needed = required(shape.get("required"), held, &child(path, "required"))?;
            let mut fields = Members::new();
            for name in names {
                if let Some(field) = held.get(name) {
                    let field = node(field, &child(&at, name), depth + 1)?;
                    fields.insert(name.to_owned(), field);
                }
            }
            normal.insert("fields".to_owned(), Value::Object(fields));
            normal.insert("required".to_owned(), needed);
        }
        _ => {}
    }
    Ok(Value::Object(normal))
}

fn bound(shape: &Members, (default, most): (u64, u64), path: &str) -> Result<Value, Misshapen> {
    let at = child(path, "max");
    match shape.get("max") {
        None => Ok(default.into()),
        Some(value @ Value::Integer(integer)) => match integer.as_u64() {
            Some(max) if (1..=most).contains(&max) => Ok(value.clone()),
            _ => wrong(&at, "range"),
        },
        Some(_) => wrong(&at, "type"),
    }
}

fn values<'a>(values: Option<&'a Value>, path: &str) -> Result<Vec<&'a str>, Misshapen> {
    let Some(values) = values else {
        return wrong(path, "required");
    };
    let Some(values) = values.as_list() else {
        return wrong(path, "type");
    };
    if !(1..=ENUM_VALUES).contains(&values.len()) {
        return wrong(path, "range");
    }
    let mut read: Vec<&str> = Vec::new();
    for (at, value) in values.iter().enumerate() {
        let at = child(path, &at.to_string());
        let Some(value) = value.as_text() else {
            return wrong(&at, "type");
        };
        if !(1..=ENUM_VALUE_CHARS).contains(&value.chars().count()) {
            return wrong(&at, "range");
        }
        if read.contains(&value) {
            return wrong(&at, "duplicate");
        }
        read.push(value);
    }
    Ok(read)
}

/// Labels name every value and no other, each in a sentence.
fn labels(labels: &Value, values: &[&str], path: &str) -> Result<(), Misshapen> {
    let Some(labels) = labels.as_object() else {
        return wrong(path, "type");
    };
    let mut named = sorted(labels).into_iter();
    if let Some(name) = named.find(|name| !values.contains(name)) {
        return wrong(&child(path, name), "enum");
    }
    if let Some(value) = values.iter().find(|value| !labels.contains_key(value)) {
        return wrong(&child(path, value), "required");
    }
    for value in values {
        let at = child(path, value);
        match labels.get(value).and_then(Value::as_text) {
            None => return wrong(&at, "type"),
            Some(label) if !(1..=ENUM_VALUE_CHARS).contains(&label.chars().count()) => {
                return wrong(&at, "range");
            }
            Some(_) => {}
        }
    }
    Ok(())
}

fn required(names: Option<&Value>, fields: &Members, path: &str) -> Result<Value, Misshapen> {
    let Some(names) = names else {
        return Ok(Value::List(Vec::new()));
    };
    let Some(names) = names.as_list() else {
        return wrong(path, "type");
    };
    let mut read: Vec<&str> = Vec::new();
    for (at, name) in names.iter().enumerate() {
        let at = child(path, &at.to_string());
        let Some(name) = name.as_text() else {
            return wrong(&at, "type");
        };
        if !fields.contains_key(name) {
            return wrong(&at, "unknown_field");
        }
        if read.contains(&name) {
            return wrong(&at, "duplicate");
        }
        read.push(name);
    }
    read.sort_unstable();
    Ok(Value::List(read.into_iter().map(Value::from).collect()))
}

#[cfg(test)]
mod tests {
    use prima::digest::Digest;
    use prima::json;
    use prima::testkit::vectors;

    use super::*;

    /// A value of a fixture's, as the wire would spell it.
    fn value(of: &serde_json::Value) -> Value {
        json::read(of.to_string().as_bytes()).unwrap()
    }

    fn digest(shape: &Value) -> String {
        Digest::of_json(shape).unwrap().to_string()
    }

    #[test]
    fn every_shape_reads_to_its_one_spelling_or_is_refused_where_it_is_wrong() {
        let vectors = vectors("canvas_shape");
        // A value is held to its shape by whoever writes one, and what a
        // reagent answers is its WIT's to say.
        vectors.assert_sections(
            &[
                "shapes",
                "canonical",
                "spellings",
                "reasons",
                "types",
                "max_depth",
            ],
            &["times", "values", "results"],
        );
        assert_eq!(vectors.section("max_depth"), MAX_DEPTH);
        let shapes = vectors.section("shapes");
        for case in shapes["valid"].as_array().unwrap() {
            let read = normal(&value(&case["shape"])).unwrap();
            assert_eq!(
                digest(&read),
                digest(&value(&case["normalized"])),
                "{}",
                case["why"]
            );
            assert_eq!(normal(&read), Ok(read));
        }
        for case in shapes["invalid"].as_array().unwrap() {
            let refused = normal(&value(&case["shape"])).unwrap_err();
            let met = (refused.path.as_str(), refused.reason);
            let expected = (
                case["path"].as_str().unwrap(),
                case["reason"].as_str().unwrap(),
            );
            assert_eq!(met, expected, "{}", case["why"]);
            assert!(vectors.section("reasons").get(refused.reason).is_some());
        }
        for case in vectors.cases("spellings") {
            for shape in case["shapes"].as_array().unwrap() {
                let read = normal(&value(shape)).unwrap();
                assert_eq!(digest(&read), case["digest"].as_str().unwrap());
            }
        }
        let canonical = vectors.section("canonical");
        let quote = normal(&value(&canonical["shape"])).unwrap();
        assert_eq!(digest(&quote), canonical["digest"].as_str().unwrap());
    }
}
