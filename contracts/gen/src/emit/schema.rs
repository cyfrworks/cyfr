// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What an operation takes, as a JSON Schema that is whole by itself: what a
//! turn's brain is told of a tool. It names no other schema, and says of
//! each argument what its person reads beside it.

use serde_json::{Map, Value, json};

use crate::model::{Family, Object, Operation, Type};

/// The schema of `op`'s arguments.
pub fn arguments(family: &Family, op: &Operation) -> Value {
    let mut schema = object(family, &op.args);
    for (argument, label) in &op.words.labels {
        if let Some(Value::Object(said)) = schema["properties"].get_mut(argument) {
            said.insert("description".to_owned(), json!(label));
        }
    }
    schema
}

fn object(family: &Family, object: &Object) -> Value {
    let properties = object.fields.iter();
    let properties: Map<String, Value> = properties
        .map(|field| (field.name.clone(), schema(family, &field.kind)))
        .collect();
    let required = object.fields.iter().filter(|field| field.required);
    let required: Vec<&str> = required.map(|field| &*field.name).collect();
    json!({
        "type": "object",
        "additionalProperties": false,
        "properties": properties,
        "required": required,
    })
}

/// A type of Prima's is a text of its length: its grammar is in no schema. So
/// is how large a document may be.
fn schema(family: &Family, kind: &Type) -> Value {
    match family.resolved(kind) {
        Type::Object(inner) => object(family, inner),
        Type::Text { min, max, .. } => {
            json!({ "type": "string", "minLength": min, "maxLength": max })
        }
        Type::Enum(words) => json!({ "type": "string", "enum": words }),
        Type::Integer { min, max, .. } => {
            json!({ "type": "integer", "minimum": min, "maximum": max })
        }
        Type::Boolean => json!({ "type": "boolean" }),
        Type::List { items, min, max } => json!({
            "type": "array",
            "items": schema(family, items),
            "minItems": min,
            "maxItems": max,
        }),
        Type::Document { .. } => json!({ "type": "object" }),
        Type::OneOf(cases) => {
            let cases = cases.iter().map(|(name, kind)| {
                json!({
                    "type": "object",
                    "additionalProperties": false,
                    "properties": { name: schema(family, kind) },
                    "required": [name],
                })
            });
            json!({ "oneOf": cases.collect::<Vec<_>>() })
        }
        Type::Ref(_) => unreachable!("a resolved type is no reference"),
    }
}
