// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What may start by itself: a function of a reagent its person uses, and of
//! those, what a webhook may start. Whoever makes a schedule, a feed or a
//! webhook asks it here, and `entry.inspect` tells a person the same before
//! they sign for one. It is asked of a person's rows alone, by whoever has
//! those and no Compendium too.

use arca::ScopedRead;
use prima::digest::Digest;
use prima::json::{self, Value};
use prima::{Class, EntryRef, Refusal};

use crate::rows::{self, CORRUPT, NOT_ACTIVE};

/// The parameter a function is given a delivery in, which no input says of
/// itself, and the record it is of (`wit/host.wit`).
pub const DELIVERY_ARGUMENT: &str = "webhook";
const DELIVERY: &str = "webhook-request";
/// The longest name of a function that a call or a trigger may name
/// (`contracts/catalog/webhook.yaml`).
const NAME_CHARS: usize = 200;

/// What there is to start by the name of a function.
#[derive(Debug, Clone, PartialEq)]
pub enum Start {
    /// No version of the entry is active: its person switched it off, or never
    /// chose one.
    Unused,
    /// That version has no function of that name to call. One that takes or answers what
    /// is no JSON is called by nobody here.
    Unknown(EntryRef),
    /// The function as its version's document describes it, and that version:
    /// the one named, or the active one.
    Function(EntryRef, Value),
}

fn text<'v>(of: &'v Value, name: &str) -> Option<&'v str> {
    of.get(name).and_then(Value::as_text)
}

/// The function `name`, as a reagent's functions document describes it.
pub fn described<'f>(functions: &'f Value, name: &str) -> Option<&'f Value> {
    let mut functions = functions.as_list().unwrap_or_default().iter();
    functions.find(|function| text(function, "name") == Some(name))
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

/// Of the version `rows` hold of `entry`, all of it: its name, its manifest
/// and what it runs. One that was removed and made again under that name is
/// another, unless it is the very same.
pub fn content(rows: &impl ScopedRead, entry: &EntryRef) -> Result<Digest, Refusal> {
    Ok(content_of(rows, &rows::held(rows, entry)?))
}

/// The same of the version `held`.
pub(crate) fn content_of(rows: &impl ScopedRead, held: &rows::Held) -> Digest {
    let artifact = held.blob(rows).digest;
    let manifest = &held.manifest;
    let all = format!("{}\n{}\n{artifact}", manifest.entry, manifest.digest);
    Digest::of(all.as_bytes())
}

/// Whether `rows` hold `entry`, at the version it names, and use it: some
/// version of it is active. Nothing starts by itself what its person
/// switched off, whichever version that names.
pub fn is_used(rows: &impl ScopedRead, entry: &EntryRef) -> Result<bool, Refusal> {
    for entry in [entry, &entry.unversioned()] {
        match rows::held(rows, entry) {
            Ok(_) => {}
            Err(why) if why.class == Class::NotFound => return Ok(false),
            Err(why) => return Err(why),
        }
    }
    Ok(true)
}

/// What there is to start of `entry` by the name `function`. An entry
/// nobody has is refused.
pub fn start(rows: &impl ScopedRead, entry: &EntryRef, function: &str) -> Result<Start, Refusal> {
    let Some((entry, functions)) = startable(rows, entry)? else {
        return Ok(Start::Unused);
    };
    let found = described(&functions, function).filter(|found| is_callable(found));
    Ok(match found {
        Some(found) => Start::Function(entry, found.clone()),
        None => Start::Unknown(entry),
    })
}

/// The names of the functions of `entry` a webhook may start, `from` that one
/// of them on and `most` at most, and whether there are more. None of one that
/// is not used.
pub(crate) fn receiving(
    rows: &impl ScopedRead,
    entry: &EntryRef,
    from: usize,
    most: usize,
) -> Result<(Vec<String>, bool), Refusal> {
    let Some((_, functions)) = startable(rows, entry)? else {
        return Ok((Vec::new(), false));
    };
    let functions = functions.as_list().unwrap_or_default().iter();
    let names = functions.filter(|it| takes_delivery(it));
    let names = names.filter_map(|it| text(it, "name"));
    let mut names = names
        .filter(|name| name.chars().count() <= NAME_CHARS)
        .skip(from);
    let listed = names.by_ref().take(most).map(str::to_owned).collect();
    Ok((listed, names.next().is_some()))
}

/// The functions document of `entry` and its version, while it is used.
fn startable(
    rows: &impl ScopedRead,
    entry: &EntryRef,
) -> Result<Option<(EntryRef, Value)>, Refusal> {
    let held = match rows::held(rows, entry) {
        Err(why) if why == NOT_ACTIVE => return Ok(None),
        held => held?,
    };
    if !is_used(rows, entry)? {
        return Ok(None);
    }
    let functions = held.functions.as_deref();
    let functions = functions.map(|text| json::read(text.as_bytes()));
    let functions = functions.transpose().map_err(|_| CORRUPT)?;
    Ok(Some((
        held.manifest.entry,
        functions.unwrap_or(Value::Null),
    )))
}
