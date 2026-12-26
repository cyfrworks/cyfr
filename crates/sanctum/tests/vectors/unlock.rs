// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `device_unlock.json`'s exchange.

use prima::json::{self, Value, object};
use prima::testkit::{cases, integer, text, vectors};

use super::{Json, value};
use crate::device::Id;
use crate::device::proof::{LIFETIME_MS, Proof};
use crate::device::unlock::{
    COMPLETE_FORM, COMPLETE_PATH, Contradictory, LOCK, REFRESH_INTERVAL_MS, SESSION_LIFETIME_MS,
    Storage, TICKET_BYTES, TICKET_LIFETIME_MS, Ticket, UNLOCK, Unlock, Unredeemed, challenged,
    read_lock,
};
use crate::ops::{SessionLockAnswer, SessionUnlockAnswer};

/// The names of an object's members, as the vector lists them.
fn names(value: &Value) -> Json {
    let names: Vec<&str> = value.as_object().unwrap().names().collect();
    names.into()
}

#[test]
fn the_exchange_is_the_vectors() {
    let vectors = vectors("device_unlock");
    vectors.assert_sections(
        &[
            // proof.rs.
            "protocol",
            "common_fields",
            "purpose_fields",
            "keys",
            "proofs",
            "verify",
            // Here.
            "exchange",
        ],
        &[],
    );
    let exchange = vectors.section("exchange").as_object().unwrap();
    let mut parts: Vec<&str> = exchange.keys().map(String::as_str).collect();
    parts.sort_unstable();
    assert_eq!(
        parts,
        [
            "capabilities",
            "http",
            "operations",
            "refresh_interval_ms",
            "session_lifetime_ms",
            // The pages the device serves its own browser on its loopback,
            // which the device alone answers.
            "shell",
            "ticket_bytes",
            "ticket_lifetime_ms",
            "units",
        ]
    );
    assert_eq!(exchange["ticket_bytes"], TICKET_BYTES);
    assert_eq!(exchange["ticket_lifetime_ms"], TICKET_LIFETIME_MS);
    assert_eq!(exchange["session_lifetime_ms"], SESSION_LIFETIME_MS);
    assert_eq!(exchange["refresh_interval_ms"], REFRESH_INTERVAL_MS);
    let complete = &exchange["http"]["unlock_complete"];
    assert_eq!(exchange["http"].as_object().unwrap().len(), 1);
    assert_eq!(complete.as_object().unwrap().len(), 4);
    assert_eq!(complete["get"], COMPLETE_PATH);
    assert_eq!(complete["post"], COMPLETE_PATH);
    assert_eq!(complete["fragment"], COMPLETE_FORM[1]);
    assert_eq!(complete["form"], Json::from(COMPLETE_FORM.to_vec()));
}

#[test]
fn an_unlock_is_a_challenge_a_proof_and_a_ticket() {
    let vectors = vectors("device_unlock");
    let exchange = vectors.section("exchange");
    let operations = &exchange["operations"];
    assert_eq!(operations.as_object().unwrap().len(), 2);
    let [begin, prove] = cases(&operations[UNLOCK]) else {
        panic!("{UNLOCK}");
    };
    let [lock] = cases(&operations[LOCK]) else {
        panic!("{LOCK}");
    };
    let proof = |name: &str| value(&vectors.section("proofs")[name]);

    let args = object([]);
    assert_eq!(names(&args), begin["args"]);
    assert_eq!(Unlock::read(&args), Ok(Unlock::Begin));
    let unlock = Proof::read(&proof("unlock")).unwrap();
    let answer = challenged(unlock.challenge());
    assert_eq!(names(&answer), begin["result"]);
    assert_eq!(answer.get("challenge"), Some(&unlock.challenge().to_json()));
    // The catalog's own answer is that very document. Its sessions are named
    // by whole ids, which the vector's is not.
    let ours = "ses_01a09fee-045b-770b-b745-a62792bb8798";
    let whole = json::write(&answer).replace("ses_001", ours);
    let read: SessionUnlockAnswer = serde_json::from_str(&whole).unwrap();
    assert!(matches!(&read, SessionUnlockAnswer::Challenge(asked) if asked.nonce.len() == 43));
    let said = serde_json::to_string(&read).unwrap();
    assert_eq!(json::read(said.as_bytes()), json::read(whole.as_bytes()));

    let args = object([("proof", proof("unlock"))]);
    assert_eq!(names(&args), prove["args"]);
    assert_eq!(
        Unlock::read(&args),
        Ok(Unlock::Prove(Box::new(unlock.clone())))
    );
    let session = unlock.challenge().session().unwrap().clone();
    let now = 1_790_000_001_000;
    let (_, answer) = Ticket::issue([7; TICKET_BYTES], session.clone(), now);
    assert_eq!(names(&answer), prove["result"]);
    // The catalog's answer holds it under the name of its case.
    let ticketed = object([("ticketed", answer.clone())]);
    let whole = json::write(&ticketed).replace("ses_001", ours);
    let read: SessionUnlockAnswer = serde_json::from_str(&whole).unwrap();
    assert!(matches!(read, SessionUnlockAnswer::Ticketed { .. }));
    assert_eq!(exchange["units"].as_object().unwrap().len(), 2);
    assert_eq!(exchange["units"]["expires_at"], "unix_ms");
    assert_eq!(exchange["units"]["ticket"], "base64url_unpadded");
    let expires_at = now + TICKET_LIFETIME_MS;
    assert_eq!(
        answer.get("expires_at").unwrap().as_integer(),
        Some(expires_at)
    );
    assert_eq!(answer.get("session_id").unwrap().as_text(), Some("ses_001"));

    let args = object([("proof", proof("lock"))]);
    assert_eq!(names(&args), lock["args"]);
    let read = read_lock(&args).unwrap();
    assert_eq!(read.challenge().session(), Some(&session));
    let locked = serde_json::to_string(&SessionLockAnswer::Locked {}).unwrap();
    assert_eq!(
        names(&json::read(locked.as_bytes()).unwrap()),
        lock["result"]
    );

    // Nothing else is asked, and no lock is asked with nothing.
    let more = object([("proof", proof("unlock")), ("session_id", "ses_001".into())]);
    assert_eq!(Unlock::read(&more).unwrap_err().name(), "unknown_field");
    let none = object([("proof", Value::Null)]);
    assert_eq!(Unlock::read(&none).unwrap_err().name(), "invalid_field");
    assert_eq!(read_lock(&object([])).unwrap_err().name(), "missing_field");
}

#[test]
fn a_ticket_begins_its_session_until_its_time() {
    let session = Id::parse("ses_001").unwrap();
    let (ticket, answer) = Ticket::issue([7; TICKET_BYTES], session.clone(), 1_000);
    let posted = answer.get("ticket").unwrap().as_text().unwrap();
    assert_eq!(prima::b64::decode_url(posted), Some(vec![7; TICKET_BYTES]));
    assert_eq!(Ticket::digest_of(posted), Some(ticket.digest()));
    let digest = ticket.digest();
    assert_eq!(ticket.redeem(&digest, 1_000), Ok(&session));
    let last = 1_000 + TICKET_LIFETIME_MS - 1;
    assert_eq!(ticket.redeem(&digest, last), Ok(&session));
    assert_eq!(ticket.redeem(&digest, last + 1), Err(Unredeemed::Expired));
    let other = prima::b64::encode_url(&[8; TICKET_BYTES]);
    let wrong = Ticket::digest_of(&other).unwrap();
    let unknown = Err(Unredeemed::UnknownTicket);
    assert_eq!(ticket.redeem(&wrong, 1_000), unknown);
    assert_eq!(ticket.redeem(&wrong, last + 1), unknown);
    let short = prima::b64::encode_url(&[7; TICKET_BYTES - 1]);
    let padded = format!("{posted}=");
    for none in [&*short, &padded, ""] {
        assert_eq!(Ticket::digest_of(none), None, "{none}");
    }
    assert!(!format!("{ticket:?} {answer:?}").contains(posted));
    assert_eq!(TICKET_LIFETIME_MS, LIFETIME_MS);
}

#[test]
fn a_device_says_what_its_disks_are() {
    let vectors = vectors("device_unlock");
    let said = &vectors.section("exchange")["capabilities"];
    assert_eq!(said.as_object().unwrap().len(), 3);
    for disk in ["root", "data"] {
        assert_eq!(said[disk], Json::from(Storage::words(disk).to_vec()));
    }
    let read = cases(&said["cases"]);
    assert_eq!(read.len(), 6);
    for case in read {
        let names = case["capabilities"].as_array().unwrap().iter();
        let names: Vec<&str> = names.map(text).collect();
        let storage = Storage::read(&names);
        if let Some(error) = case.get("error") {
            assert_eq!(error, "contradictory");
            assert_eq!(storage, Err(Contradictory), "{names:?}");
            continue;
        }
        let storage = storage.unwrap();
        assert_eq!(case["storage"].as_object().unwrap().len(), 2);
        assert_eq!(case["storage"]["root"], storage.root.name(), "{names:?}");
        assert_eq!(case["storage"]["data"], storage.data.name(), "{names:?}");
    }
    // The session is seen to at least twice before it would lapse.
    let exchange = vectors.section("exchange");
    assert_eq!(
        integer(&exchange["refresh_interval_ms"]) * 2,
        integer(&exchange["session_lifetime_ms"])
    );
}
