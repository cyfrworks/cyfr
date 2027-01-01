// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whether a value is one of a contract's types, by what the contract says
//! of it: first that it reads at all, and then that it is within every
//! bound.

use std::collections::BTreeSet;
use std::fmt;

use serde::de::{Deserialize, Deserializer, Error, MapAccess, SeqAccess, Visitor};
use serde_json::Value;

use crate::model::{Family, Object, Type};
use crate::written;

/// The document `text` is, or none when it is none or gives a member twice:
/// which of the two was meant nobody can say.
pub fn document(text: &str) -> Option<Value> {
    serde_json::from_str::<Once>(text).ok()?;
    serde_json::from_str(text).ok()
}

/// A document that gives each member once, at any depth.
struct Once;

impl<'de> Deserialize<'de> for Once {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        deserializer.deserialize_any(Once)
    }
}

impl<'de> Visitor<'de> for Once {
    type Value = Self;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a document that gives each member once")
    }

    fn visit_bool<E>(self, _: bool) -> Result<Self, E> {
        Ok(self)
    }

    fn visit_i64<E>(self, _: i64) -> Result<Self, E> {
        Ok(self)
    }

    fn visit_u64<E>(self, _: u64) -> Result<Self, E> {
        Ok(self)
    }

    fn visit_f64<E>(self, _: f64) -> Result<Self, E> {
        Ok(self)
    }

    fn visit_str<E>(self, _: &str) -> Result<Self, E> {
        Ok(self)
    }

    fn visit_unit<E>(self) -> Result<Self, E> {
        Ok(self)
    }

    fn visit_seq<A: SeqAccess<'de>>(self, mut items: A) -> Result<Self, A::Error> {
        while items.next_element::<Self>()?.is_some() {}
        Ok(self)
    }

    fn visit_map<A: MapAccess<'de>>(self, mut members: A) -> Result<Self, A::Error> {
        let mut seen = BTreeSet::new();
        while let Some((name, _)) = members.next_entry::<String, Self>()? {
            if !seen.insert(name) {
                return Err(A::Error::custom("a member is given twice"));
            }
        }
        Ok(self)
    }
}

/// Why a value is none of a type.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Fault {
    /// It is not of the type's form.
    Malformed,
    /// It is, and this member of it is past a bound.
    OutOfBounds(String),
    MessageEmpty,
}

/// Holds `value` to `object`, the arguments of a call or the subject of a
/// stream.
pub fn read(family: &Family, object: &Object, value: &Value) -> Result<(), Fault> {
    if !is_object(family, object, value) {
        return Err(Fault::Malformed);
    }
    match past_in(family, object, value) {
        Some(field) => Err(Fault::OutOfBounds(field)),
        None if object
            .message_content
            .as_ref()
            .is_some_and(|rule| !rule.holds(value)) =>
        {
            Err(Fault::MessageEmpty)
        }
        None => Ok(()),
    }
}

/// Holds `value` to `kind`: an answer, or an item of a stream.
pub fn judge(family: &Family, name: &str, kind: &Type, value: &Value) -> Result<(), Fault> {
    if !is(family, kind, value) {
        return Err(Fault::Malformed);
    }
    match past(family, name, kind, value) {
        Some(field) => Err(Fault::OutOfBounds(field)),
        None => Ok(()),
    }
}

fn is_object(family: &Family, object: &Object, value: &Value) -> bool {
    let is_shaped = value.as_object().is_some_and(|members| {
        members.keys().all(|name| object.field(name).is_some())
            && object.fields.iter().all(|field| {
                let held = members.get(&field.name);
                held.map_or(!field.required, |value| is(family, &field.kind, value))
            })
    });
    let own = object
        .rust
        .as_ref()
        .map(|rust| written::is_object(rust, value));
    is_shaped && own.is_none_or(|is_one| is_one == Some(true))
}

fn is_within(length: usize, min: u64, max: u64) -> bool {
    (min..=max).contains(&(length as u64))
}

/// Whether `value` is of `kind`'s form.
fn is(family: &Family, kind: &Type, value: &Value) -> bool {
    match family.resolved(kind) {
        // Prima reads its own type before anyone looks at how long it is.
        Type::Text {
            rust: Some(rust), ..
        } => value
            .as_str()
            .is_some_and(|text| written::is_text(rust, text) == Some(true)),
        Type::Text { .. } => value.is_string(),
        Type::Enum { values, .. } => value
            .as_str()
            .is_some_and(|word| values.iter().any(|it| it == word)),
        Type::Integer { min, .. } if *min >= 0 => value.is_u64(),
        Type::Integer { .. } => value.is_i64(),
        Type::Boolean => value.is_boolean(),
        Type::List { items, .. } => value
            .as_array()
            .is_some_and(|held| held.iter().all(|item| is(family, items, item))),
        Type::Object(object) => is_object(family, object, value),
        Type::OneOf(cases) => {
            case_of(cases, value).is_some_and(|(kind, held)| is(family, kind, held))
        }
        // Any one document reads. That it is an object is a bound of it.
        Type::Document { .. } => true,
        Type::Ref(_) => unreachable!("a resolved type is no reference"),
    }
}

/// The one case `value` names, and what it holds.
fn case_of<'t, 'v>(cases: &'t [(String, Type)], value: &'v Value) -> Option<(&'t Type, &'v Value)> {
    let members = value.as_object().filter(|members| members.len() == 1)?;
    let (name, held) = members.iter().next()?;
    let (_, kind) = cases.iter().find(|(case, _)| case == name)?;
    Some((kind, held))
}

/// The first member of `value` that is past a bound.
fn past_in(family: &Family, object: &Object, value: &Value) -> Option<String> {
    object.fields.iter().find_map(|field| {
        let held = value.get(&field.name)?;
        past(family, &field.name, &field.kind, held)
    })
}

/// What of `value`, which is of `kind`'s form and held as `name`, is past a
/// bound.
fn past(family: &Family, name: &str, kind: &Type, value: &Value) -> Option<String> {
    let unless = |within: bool| (!within).then(|| name.to_owned());
    match family.resolved(kind) {
        Type::Text { min, max, .. } => {
            let length = value.as_str().map_or(0, |text| text.chars().count());
            unless(is_within(length, *min, *max))
        }
        Type::Integer { min, max, .. } => {
            let within = |value: i64| (*min..=*max).contains(&value);
            unless(value.as_i64().is_some_and(within))
        }
        Type::List { items, min, max } => {
            let held = value.as_array().map(Vec::as_slice).unwrap_or_default();
            unless(is_within(held.len(), *min, *max))
                .or_else(|| held.iter().find_map(|item| past(family, name, items, item)))
        }
        Type::Object(object) => past_in(family, object, value),
        Type::OneOf(cases) => {
            let (kind, held) = case_of(cases, value)?;
            let case = value.as_object()?.keys().next()?;
            past(family, case, kind, held)
        }
        Type::Document { max_bytes } => {
            unless(value.is_object() && is_within(value.to_string().len(), 0, *max_bytes))
        }
        Type::Enum { .. } | Type::Boolean => None,
        Type::Ref(_) => unreachable!("a resolved type is no reference"),
    }
}
