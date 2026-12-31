// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A frame's object read member by member, each refusal naming its member:
//! how both of a runner's channels read theirs (`crate::control`,
//! `crate::relay`).

use std::ops::RangeInclusive;

use prima::mac::is_value;
use serde_json::{Map, Value};

use crate::wire::bounded;

/// Why a member does not read, and the member by its path
/// (`keys.attempt.fence`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Fault {
    /// The object declares no such member.
    Unknown(String),
    Missing(String),
    /// It is of another JSON type.
    WrongType(String),
    /// It is outside its shape.
    Invalid(String),
}

/// One object's members.
pub struct Fields<'a> {
    object: &'a Map<String, Value>,
    path: String,
}

impl<'a> Fields<'a> {
    pub fn of(object: &'a Map<String, Value>) -> Self {
        Fields {
            object,
            path: String::new(),
        }
    }

    /// `field` by its path.
    pub fn name(&self, field: &str) -> String {
        format!("{}{field}", self.path)
    }

    pub fn wrong(&self, field: &str) -> Fault {
        Fault::WrongType(self.name(field))
    }

    pub fn invalid(&self, field: &str) -> Fault {
        Fault::Invalid(self.name(field))
    }

    /// Refuses the first member that is none of `fields`, by name: the
    /// object's are held sorted.
    pub fn only(&self, fields: &[&str]) -> Result<(), Fault> {
        let unknown = self.object.keys().find(|key| !fields.contains(&&***key));
        unknown.map_or(Ok(()), |unknown| Err(Fault::Unknown(self.name(unknown))))
    }

    pub fn member(&self, field: &str) -> Result<&'a Value, Fault> {
        self.object
            .get(field)
            .ok_or_else(|| Fault::Missing(self.name(field)))
    }

    /// A member that is always there, and null when it holds nothing.
    pub fn nullable<T, E: From<Fault>>(
        &self,
        field: &str,
        read: impl Fn(&Self, &str) -> Result<T, E>,
    ) -> Result<Option<T>, E> {
        if self.member(field)?.is_null() {
            Ok(None)
        } else {
            read(self, field).map(Some)
        }
    }

    pub fn string(&self, field: &str) -> Result<&'a str, Fault> {
        self.member(field)?
            .as_str()
            .ok_or_else(|| self.wrong(field))
    }

    /// A text that `is` one of its field's.
    pub fn that(&self, field: &str, is: impl Fn(&str) -> bool) -> Result<String, Fault> {
        let value = self.string(field)?;
        is(value)
            .then(|| value.to_owned())
            .ok_or_else(|| self.invalid(field))
    }

    pub fn id(&self, field: &str) -> Result<String, Fault> {
        self.that(field, is_value)
    }

    pub fn boolean(&self, field: &str) -> Result<bool, Fault> {
        self.member(field)?
            .as_bool()
            .ok_or_else(|| self.wrong(field))
    }

    pub fn integer(&self, field: &str, range: RangeInclusive<u64>) -> Result<u64, Fault> {
        bounded(self.member(field)?, range).map_err(|is_integer| {
            if is_integer {
                self.invalid(field)
            } else {
                self.wrong(field)
            }
        })
    }

    pub fn list(&self, field: &str) -> Result<&'a [Value], Fault> {
        match self.member(field)? {
            Value::Array(values) => Ok(values),
            _ => Err(self.wrong(field)),
        }
    }

    pub fn object(&self, field: &str) -> Result<Self, Fault> {
        match self.member(field)? {
            Value::Object(object) => Ok(Fields {
                object,
                path: format!("{}.", self.name(field)),
            }),
            _ => Err(self.wrong(field)),
        }
    }
}
