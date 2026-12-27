// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `catalog_digest.json`: what of a catalog is hashed, and which edits of it
//! are of the wire. The generator and the browser's kernel are held to the
//! same file.

use std::collections::BTreeSet;
use std::path::Path;

use prima::json::{Value, object};
use prima::testkit::{Vectors, cases, own_vectors, text};
use prism_host::catalog_digest::{digest, project};
use serde_json::Value as Json;

use crate::value;

/// `contracts/schema/catalog.schema.json`, which says what the defaults are.
fn schema() -> Value {
    let here = Path::new(env!("CARGO_MANIFEST_DIR"));
    let path = here.join("../../../contracts/schema/catalog.schema.json");
    prima::json::read(&std::fs::read(path).unwrap()).unwrap()
}

/// The digest of a whole catalog, each family by its name.
fn digest_of(catalog: &Json) -> String {
    let families = catalog.as_object().unwrap().iter();
    let families: Vec<(&str, Value)> = families.map(|(name, it)| (&**name, value(it))).collect();
    digest(&families, &schema()).unwrap().to_string()
}

/// `catalog` with what is at each edit's `at` as its `to`, or taken out.
fn edited(catalog: &Json, edits: &Json) -> Json {
    let mut whole = catalog.clone();
    for edit in cases(edits) {
        let at = text(&edit["at"]);
        let (within, name) = at.rsplit_once('/').unwrap();
        let held = whole
            .pointer_mut(within)
            .unwrap_or_else(|| panic!("{at} is nowhere"));
        match (edit.get("to"), held) {
            (Some(to), Json::Array(items)) => items[name.parse::<usize>().unwrap()] = to.clone(),
            (Some(to), held) => held[name] = to.clone(),
            (None, held) => {
                let gone = held.as_object_mut().unwrap().remove(name);
                assert!(gone.is_some(), "{at} is not there to be taken out");
            }
        }
    }
    whole
}

fn vectors() -> (Vectors, &'static Json, &'static str) {
    let vectors = own_vectors("catalog_digest");
    let sections = ["catalog", "projection", "digest", "keeps", "changes"];
    vectors.assert_sections(&sections, &[]);
    let (catalog, digest) = (vectors.section("catalog"), vectors.section("digest"));
    (vectors, catalog, text(digest))
}

#[test]
fn a_catalog_is_hashed_as_the_vector_has_it() {
    let (vectors, catalog, digest) = vectors();
    let families = catalog.as_object().unwrap().iter();
    let projected: prima::json::Members = families
        .map(|(name, it)| (name.clone(), project(&value(it), &schema()).unwrap()))
        .collect();
    let whole = object([("v", 1.into()), ("families", Value::Object(projected))]);
    assert_eq!(whole, value(vectors.section("projection")));
    assert_eq!(digest_of(catalog), digest);
}

#[test]
fn what_only_tells_a_reader_something_keeps_the_digest() {
    let (vectors, catalog, digest) = vectors();
    let keeps = vectors.cases("keeps");
    assert_eq!(keeps.len(), 18);
    for case in keeps {
        let written = match case.get("catalog") {
            Some(whole) => whole.clone(),
            None => edited(catalog, &case["edits"]),
        };
        assert_eq!(digest_of(&written), digest, "{}", case["why"]);
    }
}

#[test]
fn what_is_of_the_wire_changes_the_digest() {
    let (vectors, catalog, digest) = vectors();
    let changes = vectors.cases("changes");
    assert_eq!(changes.len(), 26);
    let mut digests = BTreeSet::from([digest.to_owned()]);
    for case in changes {
        let came = digest_of(&edited(catalog, &case["edits"]));
        assert_eq!(came, case["digest"], "{}", case["why"]);
        assert!(digests.insert(came), "{}: another has it", case["why"]);
    }
}
