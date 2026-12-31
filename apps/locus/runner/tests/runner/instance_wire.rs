// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The ids CYFR sends name their CYFR (`prima::locus::instance`,
//! `contracts/vectors/instance_wire.json`): to the runner they stay opaque
//! text. Every encoding is an id the assignment takes, an assignment
//! carrying them reads with each as sent (one naming two CYFRs too: that
//! refusal is CYFR's own), and one past the wire's bound is refused.

use std::path::PathBuf;

use serde_json::Value;

use prima::b64;
use prima::locus::worker::{Assignment, Token, TokenRefusal};
use prima::mac::is_value;

fn fixture(name: &str) -> Value {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../contracts/vectors")
        .join(name);
    let text = std::fs::read_to_string(&path)
        .unwrap_or_else(|error| panic!("{}: {error}", path.display()));
    serde_json::from_str(&text).unwrap_or_else(|error| panic!("{}: {error}", path.display()))
}

fn s(value: &Value) -> &str {
    value.as_str().expect("a string")
}

const IDS: [&str; 5] = [
    "athanor_id",
    "execution_id",
    "attempt",
    "parent_execution_id",
    "root_execution_id",
];

// worker_auth.json's assignment, its ids those of `ids`, under a MAC the
// read leaves unchecked.
fn token(ids: &Value) -> Token {
    let auth = fixture("worker_auth.json");
    let mut payload: Value = serde_json::from_str(s(&auth["assignment"]["payload"])).expect("JSON");
    for id in IDS {
        payload[id] = ids[id].clone();
    }
    let mac = b64::encode_url(&[0u8; 32]);
    let payload = b64::encode_url(payload.to_string().as_bytes());
    Token::from_wire(format!("{payload}.{mac}"))
}

#[test]
fn every_encoding_is_an_id_the_runner_takes() {
    let vectors = fixture("instance_wire.json");
    let encode = vectors["encode"].as_array().expect("encode");
    assert!(!encode.is_empty(), "the vectors hold no encodings");
    for case in encode {
        assert!(is_value(s(&case["wire"])), "{}", s(&case["name"]));
    }
    for case in vectors["over_bound"].as_array().expect("over_bound") {
        assert!(!is_value(s(&case["wire"])), "{}", s(&case["name"]));
    }
}

#[test]
fn an_assignment_of_encoded_ids_reads_each_as_sent() {
    let vectors = fixture("instance_wire.json");
    for case in ["one_cyfr", "two_cyfrs"] {
        let ids = &vectors["assignments"][case]["ids"];
        let read = Assignment::read(&token(ids)).unwrap_or_else(|r| panic!("{case}: {r:?}"));
        let attempt = &read.attempt;
        assert_eq!(attempt.athanor_id, s(&ids["athanor_id"]), "{case}");
        assert_eq!(attempt.execution_id, s(&ids["execution_id"]), "{case}");
        assert_eq!(attempt.attempt, s(&ids["attempt"]), "{case}");
        assert_eq!(
            read.parent_execution_id.as_deref(),
            Some(s(&ids["parent_execution_id"])),
            "{case}"
        );
        assert_eq!(
            read.root_execution_id,
            s(&ids["root_execution_id"]),
            "{case}"
        );
    }
}

#[test]
fn an_assignment_past_the_bound_is_refused() {
    let vectors = fixture("instance_wire.json");
    let mut ids = vectors["assignments"]["one_cyfr"]["ids"].clone();
    for case in vectors["over_bound"].as_array().expect("over_bound") {
        ids["athanor_id"] = case["wire"].clone();
        assert_eq!(
            Assignment::read(&token(&ids)).err(),
            Some(TokenRefusal::Malformed),
            "{}",
            s(&case["name"])
        );
    }
}
