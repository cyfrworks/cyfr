// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `contracts/vectors/catalog_digest.json`: what of a catalog is hashed, and
//! which edits of it are of the wire.

use std::collections::BTreeSet;

use contracts_gen::{digest, load};
use serde::Deserialize;
use serde_json::{Map, Value};

use crate::support::read;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Vectors {
    comment: String,
    catalog: Map<String, Value>,
    projection: Value,
    digest: String,
    keeps: Vec<Keeps>,
    changes: Vec<Changes>,
}

/// An edit, or the whole of a catalog that is written otherwise.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Keeps {
    why: String,
    #[serde(default)]
    edits: Vec<Edit>,
    catalog: Option<Map<String, Value>>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Changes {
    why: String,
    edits: Vec<Edit>,
    digest: String,
}

/// What is at `at` is `to`, or is not there.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Edit {
    at: String,
    to: Option<Value>,
}

fn vectors() -> Vectors {
    serde_json::from_value(read("contracts/vectors/catalog_digest.json")).unwrap()
}

fn edited(catalog: &Map<String, Value>, edits: &[Edit]) -> Map<String, Value> {
    let mut whole = Value::Object(catalog.clone());
    for Edit { at, to } in edits {
        let (within, name) = at.rsplit_once('/').unwrap();
        let held = whole.pointer_mut(within).unwrap_or_else(|| panic!("{at}"));
        match (to, held) {
            (Some(to), Value::Array(items)) => items[name.parse::<usize>().unwrap()] = to.clone(),
            (Some(to), held) => held[name] = to.clone(),
            (None, held) => {
                let gone = held.as_object_mut().unwrap().remove(name);
                assert!(gone.is_some(), "{at} is not there to be taken out");
            }
        }
    }
    let Value::Object(edited) = whole else {
        unreachable!("an edit is of a member")
    };
    edited
}

fn files(catalog: &Map<String, Value>) -> Vec<(String, Value)> {
    catalog.clone().into_iter().collect()
}

fn digest_of(catalog: &Map<String, Value>) -> String {
    digest::of(&read(load::SCHEMA), &files(catalog)).unwrap()
}

#[test]
fn a_catalog_is_hashed_as_the_vector_has_it() {
    let vectors = vectors();
    assert!(!vectors.comment.is_empty());
    let projection = digest::projection(&read(load::SCHEMA), &files(&vectors.catalog));
    assert_eq!(projection, vectors.projection);
    assert_eq!(digest_of(&vectors.catalog), vectors.digest);
}

#[test]
fn what_only_tells_a_reader_something_keeps_the_digest() {
    let vectors = vectors();
    assert_eq!(vectors.keeps.len(), 15);
    for Keeps {
        why,
        edits,
        catalog,
    } in &vectors.keeps
    {
        assert_ne!(edits.is_empty(), catalog.is_none(), "{why}");
        let written = catalog
            .clone()
            .unwrap_or_else(|| edited(&vectors.catalog, edits));
        assert_eq!(digest_of(&written), vectors.digest, "{why}");
    }
}

#[test]
fn what_is_of_the_wire_changes_the_digest() {
    let vectors = vectors();
    assert_eq!(vectors.changes.len(), 26);
    let mut digests = BTreeSet::from([vectors.digest.clone()]);
    for Changes { why, edits, digest } in &vectors.changes {
        assert_eq!(
            digest_of(&edited(&vectors.catalog, edits)),
            *digest,
            "{why}"
        );
        assert!(digests.insert(digest.clone()), "{why}: another has it");
    }
}

/// Every default the schema gives is written out, whichever it is: one that
/// is added to the schema is one that saying it and leaving it out are alike
/// for.
#[test]
fn every_default_of_the_schema_is_in_the_projection() {
    let schema = read(load::SCHEMA);
    let vectors = vectors();
    let mut defaults = 0;
    for (kind, member) in [("Operation", "operations"), ("Stream", "streams")] {
        let declared = schema["$defs"][kind]["properties"].as_object().unwrap();
        for (name, says) in declared {
            let Some(default) = says.get("default") else {
                continue;
            };
            defaults += 1;
            for family in vectors.projection["families"].as_object().unwrap().values() {
                for held in family[member].as_object().into_iter().flatten() {
                    let is_said = held.1.get(name).is_some();
                    assert!(is_said, "{} says nothing of {name}: {default}", held.0);
                }
            }
        }
    }
    assert_eq!(defaults, 4);
}
