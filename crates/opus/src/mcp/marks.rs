// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The arguments a tool asks to have said in headers too, so that whoever
//! stands before its server can route by them: each property of its schema
//! that is marked `x-mcp-header`.

use std::collections::BTreeSet;

use prima::json::{MAX_SAFE_INTEGER, Value};
use prima::net;

use super::message::{ARGUMENT_HEADER, as_header};

const MARK: &str = "x-mcp-header";

/// The keywords of a schema that hold a schema, or a list of them.
const HOLD_SCHEMAS: [&str; 16] = [
    "additionalItems",
    "additionalProperties",
    "allOf",
    "anyOf",
    "contains",
    "contentSchema",
    "else",
    "if",
    "items",
    "not",
    "oneOf",
    "prefixItems",
    "propertyNames",
    "then",
    "unevaluatedItems",
    "unevaluatedProperties",
];
/// Those that hold schemas by name, but `properties`, which alone keeps a
/// mark where an argument is.
const HOLD_NAMED: [&str; 5] = [
    "$defs",
    "definitions",
    "dependencies",
    "dependentSchemas",
    "patternProperties",
];

/// Where in a schema something stands.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Place {
    Root,
    /// Under names of properties alone, so an argument is there.
    Argument,
    /// Anywhere else a schema may stand.
    Elsewhere,
}

/// The headers a call of a tool with this `schema` carries of its
/// `arguments`, or none at all where the protocol does not let the schema be
/// marked as it is. A marked argument that is not given has no header.
///
/// A mark stands on a property, names each header once and one a header can
/// be named, and is of a text, an integer or a boolean. Which of them it is
/// of is said, so that a header is never a rendering its server would spell
/// otherwise. One that would name a header a credential goes in is not let
/// be either: nothing but the credential itself is sent there.
pub(crate) fn mirrored(schema: &Value, arguments: &Value) -> Option<Vec<(String, String)>> {
    let mut found = Vec::new();
    walk(schema, Place::Root, Some(arguments), &mut found)?;
    let names: BTreeSet<&String> = found.iter().map(|(name, _)| name).collect();
    if names.len() != found.len() {
        return None;
    }
    let said = found
        .into_iter()
        .filter_map(|(name, value)| Some((name, as_header(&value?))));
    Some(said.collect())
}

/// Finds every mark at and below `schema`. `value` is what the call has
/// there. None where a mark may not stand.
fn walk(
    schema: &Value,
    place: Place,
    value: Option<&Value>,
    found: &mut Vec<(String, Option<String>)>,
) -> Option<()> {
    let Some(members) = schema.as_object() else {
        return Some(());
    };
    if let Some(mark) = members.get(MARK) {
        let of_one = place == Place::Argument && members.get("type").is_some_and(is_simple);
        let name = mark.as_text().filter(|name| of_one && is_token(name))?;
        let name = format!("{ARGUMENT_HEADER}{}", name.to_ascii_lowercase());
        if net::is_credential(&name) {
            return None;
        }
        found.push((name, value.and_then(spelled)));
    }
    for (keyword, held) in members.iter() {
        if keyword == "properties"
            && let Some(properties) = held.as_object()
        {
            for (name, property) in properties.iter() {
                let (place, value) = match place {
                    Place::Elsewhere => (Place::Elsewhere, None),
                    Place::Root | Place::Argument => {
                        (Place::Argument, value.and_then(|value| value.get(name)))
                    }
                };
                walk(property, place, value, found)?;
            }
        } else if HOLD_NAMED.contains(&keyword) {
            for (_, schema) in held.as_object().into_iter().flat_map(|held| held.iter()) {
                walk(schema, Place::Elsewhere, None, found)?;
            }
        } else if HOLD_SCHEMAS.contains(&keyword) {
            let schemas = held.as_list().unwrap_or(std::slice::from_ref(held));
            for schema in schemas {
                walk(schema, Place::Elsewhere, None, found)?;
            }
        }
        // Whatever else is there describes, and marks nothing.
    }
    Some(())
}

/// Whether `kind`, a schema's `type`, is one a header can carry: alone, or
/// beside nothing at all.
fn is_simple(kind: &Value) -> bool {
    let simple = |kind: &Value| {
        let kind = kind.as_text();
        kind.is_some_and(|kind| matches!(kind, "string" | "integer" | "boolean"))
    };
    let null = |kind: &Value| kind.as_text() == Some("null");
    match kind.as_list() {
        None => simple(kind),
        Some([one]) => simple(one),
        Some([one, other]) => simple(one) && null(other) || null(one) && simple(other),
        Some(_) => false,
    }
}

/// `value` as a header says it, or none for what no header carries.
fn spelled(value: &Value) -> Option<String> {
    match value {
        Value::Text(text) => Some(text.clone()),
        Value::Bool(yes) => Some(yes.to_string()),
        Value::Integer(number) => {
            let near = number.as_i64()?.unsigned_abs() <= MAX_SAFE_INTEGER;
            near.then(|| number.as_str().to_owned())
        }
        Value::Null | Value::Float(_) | Value::List(_) | Value::Object(_) => None,
    }
}

/// Whether `name` can be a header's: the characters a token is made of.
pub(crate) fn is_token(name: &str) -> bool {
    let token = |b: u8| b.is_ascii_alphanumeric() || b"!#$%&'*+-.^_`|~".contains(&b);
    !name.is_empty() && name.bytes().all(token)
}
