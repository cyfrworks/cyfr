// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `device_unlock.json`'s exchange, as the catalog's own answers say it. The
//! rest of the file is `prima::device`'s to read.

use prima::device::Id;
use prima::device::proof::Proof;
use prima::device::unlock::{TICKET_BYTES, Ticket, challenged};
use prima::json::{self, object};
use prima::testkit::vectors;

use crate::ops::{SessionLockAnswer, SessionUnlockAnswer};

/// The catalog's sessions are named by whole ids, which the vector's is not.
const SESSION: &str = "ses_01a09fee-045b-770b-b745-a62792bb8798";

#[test]
fn the_catalogs_answers_are_the_device_protocols_documents() {
    let vectors = vectors("device_unlock");
    let proof = vectors.section("proofs")["unlock"].to_string();
    let proof = Proof::read(&json::read(proof.as_bytes()).unwrap()).unwrap();
    let whole = json::write(&challenged(proof.challenge())).replace("ses_001", SESSION);
    let read: SessionUnlockAnswer = serde_json::from_str(&whole).unwrap();
    assert!(matches!(&read, SessionUnlockAnswer::Challenge(asked) if asked.nonce.len() == 43));
    let said = serde_json::to_string(&read).unwrap();
    assert_eq!(json::read(said.as_bytes()), json::read(whole.as_bytes()));

    // A ticket is held under the name of its case.
    let session = Id::parse(SESSION).unwrap();
    let (_, answer) = Ticket::issue([7; TICKET_BYTES], session, 1_790_000_001_000);
    let whole = json::write(&object([("ticketed", answer)]));
    let read: SessionUnlockAnswer = serde_json::from_str(&whole).unwrap();
    assert!(matches!(read, SessionUnlockAnswer::Ticketed { .. }));

    let locked = serde_json::to_value(SessionLockAnswer::Locked {}).unwrap();
    let names: Vec<&str> = locked
        .as_object()
        .unwrap()
        .keys()
        .map(String::as_str)
        .collect();
    let lock = &vectors.section("exchange")["operations"]["session.lock"][0];
    assert_eq!(serde_json::Value::from(names), lock["result"]);
}
