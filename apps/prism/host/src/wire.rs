// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the host's own seams are written in: closed records, and JSON that
//! is carried on as it came.

use prima::json::{self, Members, Unreadable, Value};
use serde::{Serialize, Serializer};
use serde_json::value::RawValue;
use zeroize::{Zeroize as _, Zeroizing};

/// A document that is none of its seam's: the member at fault, and never
/// what it holds.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Unfit(pub &'static str);

/// The members of a closed record.
#[derive(Clone, Copy)]
pub(crate) struct Fields<'a>(&'a Members);

impl<'a> Fields<'a> {
    /// `value`'s members. `what` names the whole document.
    pub(crate) fn of(value: &'a Value, what: &'static str) -> Result<Self, Unfit> {
        value.as_object().map(Self).ok_or(Unfit(what))
    }

    /// Holds the record to each of `required`, any of `optional`, and no
    /// other. A member there is none of is said as `what`, the whole.
    pub(crate) fn only(
        self,
        what: &'static str,
        required: &[&'static str],
        optional: &[&'static str],
    ) -> Result<Self, Unfit> {
        let known = |name: &str| required.contains(&name) || optional.contains(&name);
        if !self.0.names().all(known) {
            return Err(Unfit(what));
        }
        match required.iter().find(|name| !self.0.contains_key(name)) {
            Some(name) => Err(Unfit(name)),
            None => Ok(self),
        }
    }

    pub(crate) fn get(self, name: &str) -> Option<&'a Value> {
        self.0.get(name)
    }

    pub(crate) fn need<T>(
        self,
        name: &'static str,
        read: impl FnOnce(&'a Value) -> Option<T>,
    ) -> Result<T, Unfit> {
        self.get(name).and_then(read).ok_or(Unfit(name))
    }

    /// A member that may be left out. A `null` is no way to leave it out.
    pub(crate) fn may<T>(
        self,
        name: &'static str,
        read: impl FnOnce(&'a Value) -> Option<T>,
    ) -> Result<Option<T>, Unfit> {
        self.get(name)
            .map(|value| read(value).ok_or(Unfit(name)))
            .transpose()
    }
}

/// Text of 1 to `max` characters.
pub(crate) fn text(value: &Value, max: usize) -> Option<&str> {
    let text = value.as_text()?;
    (!text.is_empty() && text.chars().count() <= max).then_some(text)
}

/// The one member of a case's object, and what it holds.
pub(crate) fn case(value: &Value) -> Option<(&str, &Value)> {
    let members = value.as_object().filter(|members| members.len() == 1)?;
    members.iter().next()
}

/// Whether `value` is `{}`.
pub(crate) fn is_nothing(value: &Value) -> bool {
    value.as_object().is_some_and(Members::is_empty)
}

/// A document that may hold what a person typed: every text of it is
/// overwritten when it is dropped.
#[derive(Clone, PartialEq)]
pub struct Wiped(Value);

/// That there is one and nothing of it: a value's own `Debug` says how long
/// each text is, and how long a secret is, is something to know.
impl std::fmt::Debug for Wiped {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("what was typed")
    }
}

impl Wiped {
    pub(crate) fn new(value: Value) -> Self {
        Self(value)
    }
}

impl std::ops::Deref for Wiped {
    type Target = Value;

    fn deref(&self) -> &Value {
        &self.0
    }
}

impl Drop for Wiped {
    fn drop(&mut self) {
        wipe(std::mem::replace(&mut self.0, Value::Null));
    }
}

fn wipe(value: Value) {
    match value {
        Value::Null | Value::Bool(_) | Value::Integer(_) | Value::Float(_) => {}
        Value::Text(mut text) => text.zeroize(),
        Value::List(items) => items.into_iter().for_each(wipe),
        Value::Object(mut members) => {
            let names: Vec<String> = members.names().map(str::to_owned).collect();
            for name in names {
                members.remove(&name).into_iter().for_each(wipe);
            }
        }
    }
}

/// Text that is carried and never printed: a frame, an address with an
/// attempt in it, or what a person wrote.
#[derive(Clone, PartialEq, Eq)]
pub struct Text(pub String);

/// How long it is and never what it says.
impl std::fmt::Debug for Text {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{} bytes of text", self.0.len())
    }
}

/// Text that is its person's secret and is shown to them: overwritten as each copy is
/// let go of, and never printed.
#[derive(Clone, PartialEq, Eq)]
pub struct Private(Zeroizing<String>);

impl Private {
    pub fn of(text: &str) -> Self {
        Self(text.to_owned().into())
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl std::fmt::Debug for Private {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("what is theirs alone")
    }
}

impl Serialize for Private {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(&self.0)
    }
}

/// JSON the host passes on and does not judge, in the text it came in. It may
/// hold what is shown once: each copy is overwritten as it is let go of.
#[derive(Clone, PartialEq, Eq)]
pub struct Raw(Zeroizing<String>);

impl Raw {
    pub fn parse(text: &str) -> Result<Self, Unreadable> {
        json::read(text.as_bytes())?;
        Ok(Self(text.to_owned().into()))
    }

    pub fn of(value: &Value) -> Self {
        Self(json::write(value).into())
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }

    pub fn value(&self) -> Value {
        json::read(self.0.as_bytes()).unwrap_or(Value::Null)
    }
}

/// How long it is and never what it says.
impl std::fmt::Debug for Raw {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{} bytes of JSON", self.0.len())
    }
}

impl Serialize for Raw {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serde_json::from_str::<&RawValue>(&self.0)
            .map_err(serde::ser::Error::custom)?
            .serialize(serializer)
    }
}

/// `value` as the text of the document it serializes to. What the host
/// writes itself always has one.
pub(crate) fn written(value: &impl Serialize) -> String {
    serde_json::to_string(value).expect("what the host writes is JSON")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn what_is_carried_on_is_overwritten_as_it_goes() {
        fn is_overwritten<T: zeroize::ZeroizeOnDrop>(_: &T) {}
        let raw = Raw::parse(r#"{"token": "t0ken"}"#).unwrap();
        is_overwritten(&raw.0);
        is_overwritten(&Raw::of(&raw.value()).0);
        assert_eq!(written(&raw), raw.as_str());
    }
}
