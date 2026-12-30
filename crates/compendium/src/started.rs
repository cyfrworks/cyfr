// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What may start by itself: a function of a reagent its person uses, and of
//! those, what a webhook may start. Whoever makes a schedule, a feed or a
//! webhook asks it here, and `entry.inspect` tells a person the same before
//! they sign for one.

use arca::ScopedRead;
use prima::json::Value;
use prima::{Class, EntryRef, Refusal};

use crate::entries::Entries;

/// The parameter a function is given a delivery in, which no input says of
/// itself, and the record it is of (`wit/host.wit`).
pub const DELIVERY_ARGUMENT: &str = "webhook";
const DELIVERY: &str = "webhook-request";

/// What there is to start by the name of a function.
#[derive(Debug, Clone, PartialEq)]
pub enum Start {
    /// No version of the entry is active: its person switched it off, or never
    /// chose one.
    Unused,
    /// It has no function of that name to call. One that takes or answers what
    /// is no JSON is called by nobody here.
    Unknown,
    /// The function as its version's document describes it, and that version:
    /// the one named, or the active one.
    Function(EntryRef, Value),
}

fn text<'v>(of: &'v Value, name: &str) -> Option<&'v str> {
    of.get(name).and_then(Value::as_text)
}

fn is_callable(function: &Value) -> bool {
    function.get("json").and_then(Value::as_bool) == Some(true)
}

/// Whether `function`, of a functions document, is one a webhook may start: it
/// takes a delivery.
pub fn takes_delivery(function: &Value) -> bool {
    let params = function.get("params").and_then(Value::as_list);
    let mut params = params.unwrap_or_default().iter();
    is_callable(function)
        && params.any(|param| {
            let record = param.get("type").and_then(|ty| ty.get("record"));
            text(param, "name") == Some(DELIVERY_ARGUMENT)
                && record.and_then(|record| text(record, "name")) == Some(DELIVERY)
        })
}

impl Entries {
    /// Whether `rows` hold `entry`, at the version it names, and use it: some
    /// version of it is active. Nothing starts by itself what its person
    /// switched off, whichever version that names.
    pub fn is_used(&self, rows: &impl ScopedRead, entry: &EntryRef) -> Result<bool, Refusal> {
        for entry in [entry, &entry.unversioned()] {
            match self.version(rows, entry) {
                Ok(_) => {}
                Err(why) if why.class == Class::NotFound => return Ok(false),
                Err(why) => return Err(why),
            }
        }
        Ok(true)
    }

    /// What there is to start of `entry` by the name `function`. An entry
    /// nobody has is refused.
    pub fn start(
        &self,
        rows: &impl ScopedRead,
        entry: &EntryRef,
        function: &str,
    ) -> Result<Start, Refusal> {
        let Some((entry, functions)) = self.startable(rows, entry)? else {
            return Ok(Start::Unused);
        };
        let mut found = functions.into_iter();
        let found = found.find(|it| text(it, "name") == Some(function) && is_callable(it));
        Ok(found.map_or(Start::Unknown, |found| Start::Function(entry, found)))
    }

    /// The names of the functions of `entry` a webhook may start, `most` of
    /// them at most. None of one that is not used.
    pub(crate) fn receiving(
        &self,
        rows: &impl ScopedRead,
        entry: &EntryRef,
        most: usize,
    ) -> Result<Vec<String>, Refusal> {
        let functions = self.startable(rows, entry)?.map(|(_, functions)| functions);
        let functions = functions.unwrap_or_default().into_iter();
        let names = functions.filter(takes_delivery);
        let names = names.filter_map(|it| text(&it, "name").map(str::to_owned));
        Ok(names.take(most).collect())
    }

    /// Every function of `entry` and its version, while it is used.
    fn startable(
        &self,
        rows: &impl ScopedRead,
        entry: &EntryRef,
    ) -> Result<Option<(EntryRef, Vec<Value>)>, Refusal> {
        let held = match self.inspect(rows, entry) {
            Err(why) if why.class == Class::NotFound && entry.version().is_none() => {
                return if self.has_entry(rows, entry)? {
                    Ok(None)
                } else {
                    Err(why)
                };
            }
            held => held?,
        };
        if !self.is_used(rows, entry)? {
            return Ok(None);
        }
        let functions = held.functions.as_ref().and_then(Value::as_list);
        Ok(Some((held.entry, functions.unwrap_or_default().to_vec())))
    }
}
