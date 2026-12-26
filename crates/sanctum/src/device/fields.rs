// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The closed records these documents are, and what their fields hold.

use std::fmt;

use prima::b64;
use prima::digest::Digest;
use prima::identity::Identifier;
use prima::identity::grammar::{Home, Invalid, is_shown};
use prima::jcs;
use prima::json::{MAX_SAFE_INTEGER, Members, Value};

const MAX_ID_BYTES: usize = 128;

/// What one side calls a thing the other only names back: 1 to 128 of
/// `A-Za-z0-9_-`, a letter or a digit first.
#[derive(Clone, PartialEq, Eq, Hash)]
pub struct Id(String);

impl Id {
    pub fn parse(text: &str) -> Option<Self> {
        let held = text.starts_with(|c: char| c.is_ascii_alphanumeric())
            && text.len() <= MAX_ID_BYTES
            && text
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-');
        held.then(|| Self(text.to_owned()))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl fmt::Display for Id {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl fmt::Debug for Id {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Display::fmt(self, f)
    }
}

pub(super) const fn invalid(name: &'static str) -> Invalid {
    Invalid::InvalidField(std::borrow::Cow::Borrowed(name))
}

/// The members of a closed record.
#[derive(Clone, Copy)]
pub(super) struct Fields<'a>(&'a Members);

impl<'a> Fields<'a> {
    /// `value`'s members, before any is held to the record. `what` names
    /// the whole document.
    pub(super) fn of(value: &'a Value, what: &'static str) -> Result<Self, Invalid> {
        value.as_object().map(Self).ok_or(invalid(what))
    }

    pub(super) fn protocol(self, protocol: &str) -> Result<(), Invalid> {
        match self.0.get("protocol") {
            None => Err(Invalid::MissingField("protocol")),
            Some(value) if value.as_text() == Some(protocol) => Ok(()),
            Some(_) => Err(Invalid::WrongProtocol),
        }
    }

    /// Holds the record to these members: each of `required`, any of
    /// `optional`, and no other.
    pub(super) fn only(
        self,
        required: &[&'static str],
        optional: &[&'static str],
    ) -> Result<(), Invalid> {
        let known = |name: &&str| required.contains(name) || optional.contains(name);
        if let Some(name) = self.0.names().find(|name| !known(name)) {
            return Err(Invalid::UnknownField(name.to_owned()));
        }
        match required.iter().find(|name| !self.0.contains_key(name)) {
            Some(name) => Err(Invalid::MissingField(name)),
            None => Ok(()),
        }
    }

    pub(super) fn get(self, name: &str) -> Option<&'a Value> {
        self.0.get(name)
    }

    pub(super) fn need<T>(
        self,
        name: &'static str,
        read: impl FnOnce(&'a Value) -> Option<T>,
    ) -> Result<T, Invalid> {
        self.get(name).and_then(read).ok_or(invalid(name))
    }

    /// A field that may be left out. A `null` is no way to leave it out.
    pub(super) fn may<T>(
        self,
        name: &'static str,
        read: impl FnOnce(&'a Value) -> Option<T>,
    ) -> Result<Option<T>, Invalid> {
        self.get(name)
            .map(|value| read(value).ok_or(invalid(name)))
            .transpose()
    }
}

/// The canonical form of a document written here, whose integers are all
/// ones it can hold.
pub(super) fn written(value: &Value) -> String {
    jcs::canonical(value).unwrap_or_default()
}

pub(super) fn id(value: &Value) -> Option<Id> {
    Id::parse(value.as_text()?)
}

pub(super) fn digest(value: &Value) -> Option<Digest> {
    Digest::parse(value.as_text()?).ok()
}

pub(super) fn identifier(value: &Value) -> Option<Identifier> {
    Identifier::parse(value.as_text()?)
}

pub(super) fn home(value: &Value) -> Option<Home> {
    Home::parse(value.as_text()?)
}

/// Milliseconds since the Unix epoch.
pub(super) fn time(value: &Value) -> Option<u64> {
    value.as_integer()
}

/// Whether `text` is of 1 to `max` bytes and one a person may be shown: what
/// a card has them sign for is held to the same (`prima::confirm`).
pub(super) fn is_line(text: &str, max: usize) -> bool {
    text.len() <= max && is_shown(text)
}

pub(super) fn line(value: &Value, max: usize) -> Option<String> {
    let text = value.as_text()?;
    is_line(text, max).then(|| text.to_owned())
}

/// `N` bytes in unpadded base64url.
pub(super) fn bytes<const N: usize>(value: &Value) -> Option<[u8; N]> {
    b64::decode_url(value.as_text()?)?.try_into().ok()
}

pub(super) fn encoded(bytes: &[u8]) -> Value {
    b64::encode_url(bytes).as_str().into()
}

pub(super) fn text(value: impl fmt::Display) -> Value {
    Value::Text(value.to_string())
}

pub(super) fn number(value: u64) -> Value {
    Value::from(value.min(MAX_SAFE_INTEGER))
}
