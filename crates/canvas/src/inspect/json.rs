// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A glTF description as it is held while a file is inspected.
//!
//! `prima::json` keeps what it reads as a wire needs it, each number with its
//! digits and each object ready to grow, which for a document of small
//! objects is a hundred times its bytes. A description is anybody's 4 MiB,
//! so here a text is borrowed from the file, a number is a double, and no
//! list has room to spare: whatever it says, it takes at most fifteen times its
//! bytes. What two readers could take two ways is refused as it is there.

use std::borrow::Cow;
use std::cell::Cell;
use std::fmt;

use prima::Refusal;
use serde::de::{DeserializeSeed, Error, MapAccess, SeqAccess, Visitor};

use super::refuse::{DEPTH, DESCRIPTION, TWICE, UNREADABLE, many};

pub(crate) enum Json<'a> {
    Null,
    Bool(bool),
    /// It is finite: a number past every double is no description's.
    Number(f64),
    Text(Cow<'a, str>),
    List(Box<[Json<'a>]>),
    /// In the order of their names, each of which is there once.
    Object(Box<[(Cow<'a, str>, Json<'a>)]>),
}

impl<'a> Json<'a> {
    /// The one value `text` spells.
    pub(crate) fn read(text: &'a [u8]) -> Result<Self, Refusal> {
        DESCRIPTION.holds(many(text))?;
        let why = Cell::new(None);
        let outermost = Level {
            inside: DEPTH.most,
            why: &why,
        };
        let mut reader = serde_json::Deserializer::from_slice(text);
        let read = outermost.deserialize(&mut reader);
        let read = read.and_then(|value| reader.end().map(|()| value));
        read.map_err(|_| why.take().unwrap_or(UNREADABLE))
    }

    pub(super) fn get(&self, name: &str) -> Option<&Self> {
        let members = self.as_object()?;
        let at = members.binary_search_by(|(it, _)| (**it).cmp(name)).ok()?;
        members.get(at).map(|(_, value)| value)
    }

    pub(super) fn as_object(&self) -> Option<&[(Cow<'a, str>, Self)]> {
        match self {
            Self::Object(members) => Some(members),
            _ => None,
        }
    }

    pub(super) fn as_list(&self) -> Option<&[Self]> {
        match self {
            Self::List(items) => Some(items),
            _ => None,
        }
    }

    pub(super) fn as_text(&self) -> Option<&str> {
        match self {
            Self::Text(text) => Some(text),
            _ => None,
        }
    }

    pub(super) fn as_number(&self) -> Option<f64> {
        match self {
            Self::Number(number) => Some(*number),
            _ => None,
        }
    }

    pub(super) fn as_bool(&self) -> Option<bool> {
        match self {
            Self::Bool(value) => Some(*value),
            _ => None,
        }
    }
}

/// Reads one value.
#[derive(Clone, Copy)]
struct Level<'r> {
    /// How many levels there may be, from this value in.
    inside: u64,
    /// Why it is refused, where that is not that it is no JSON.
    why: &'r Cell<Option<Refusal>>,
}

impl Level<'_> {
    fn refuse<T, E: Error>(self, why: Refusal) -> Result<T, E> {
        self.why.set(Some(why));
        Err(E::custom("refused"))
    }

    /// The level of what is in the list or the object that begins here.
    fn deeper<E: Error>(self) -> Result<Self, E> {
        match self.inside.checked_sub(1) {
            Some(inside) => Ok(Self { inside, ..self }),
            None => self.refuse(DEPTH.refusal),
        }
    }
}

impl<'de> DeserializeSeed<'de> for Level<'_> {
    type Value = Json<'de>;

    fn deserialize<D: serde::Deserializer<'de>>(self, reader: D) -> Result<Json<'de>, D::Error> {
        reader.deserialize_any(self)
    }
}

impl<'de> Visitor<'de> for Level<'_> {
    type Value = Json<'de>;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a value")
    }

    fn visit_unit<E: Error>(self) -> Result<Json<'de>, E> {
        Ok(Json::Null)
    }

    fn visit_bool<E: Error>(self, value: bool) -> Result<Json<'de>, E> {
        Ok(Json::Bool(value))
    }

    // An integer that a double does not hold is past what any place in a file
    // or count of it may be, and so is the double nearest to it.
    fn visit_u64<E: Error>(self, value: u64) -> Result<Json<'de>, E> {
        Ok(Json::Number(value as f64))
    }

    fn visit_i64<E: Error>(self, value: i64) -> Result<Json<'de>, E> {
        Ok(Json::Number(value as f64))
    }

    fn visit_f64<E: Error>(self, value: f64) -> Result<Json<'de>, E> {
        Ok(Json::Number(value))
    }

    fn visit_borrowed_str<E: Error>(self, text: &'de str) -> Result<Json<'de>, E> {
        Ok(Json::Text(Cow::Borrowed(text)))
    }

    fn visit_str<E: Error>(self, text: &str) -> Result<Json<'de>, E> {
        Ok(Json::Text(Cow::Owned(text.to_owned())))
    }

    fn visit_seq<A: SeqAccess<'de>>(self, mut said: A) -> Result<Json<'de>, A::Error> {
        let level = self.deeper()?;
        let mut items = Vec::new();
        while let Some(item) = said.next_element_seed(level)? {
            items.push(item);
        }
        Ok(Json::List(items.into()))
    }

    fn visit_map<A: MapAccess<'de>>(self, mut said: A) -> Result<Json<'de>, A::Error> {
        let level = self.deeper()?;
        let mut members = Vec::new();
        while let Some(name) = said.next_key_seed(level)? {
            let Json::Text(name) = name else {
                return self.refuse(UNREADABLE);
            };
            members.push((name, said.next_value_seed(level)?));
        }
        members.sort_unstable_by(|(one, _), (other, _)| one.cmp(other));
        let is_twice = |two: &[(Cow<'_, str>, _)]| matches!(two, [(a, _), (b, _)] if a == b);
        if members.windows(2).any(is_twice) {
            return self.refuse(TWICE);
        }
        Ok(Json::Object(members.into()))
    }
}
