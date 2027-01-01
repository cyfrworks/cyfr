// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The home's lasting key, which says what answers for the home and nothing
//! else.

use std::time::{SystemTime, UNIX_EPOCH};

use ed25519_dalek::{Signature, SigningKey, VerifyingKey};
use prima::b64;
use prima::device::whose::{HomeKey, Statement};
use prima::teller::{Answer, Job, TellerRefusal};

use crate::support::{Authority, home, opening};
use crate::{Rig, run};

/// The public half of a key that a home drew.
fn drawn(by: u8) -> [u8; 32] {
    SigningKey::from_bytes(&[by; 32]).verifying_key().to_bytes()
}

fn vouch(generation: u64, key: [u8; 32]) -> Job {
    Job::Vouch {
        generation: opening(generation),
        home: home(),
        key: b64::encode_url(&key),
    }
}

/// The lasting key and how long it says that `key` answers for the home.
async fn vouched(rig: &Rig, generation: u64, key: [u8; 32]) -> (HomeKey, u64) {
    let answer = rig.ask(vouch(generation, key)).await;
    let Answer::Vouched {
        home_key,
        until,
        sig,
    } = answer
    else {
        panic!("{answer:?}");
    };
    let home_key = HomeKey::parse(&home_key).unwrap();
    let sig = b64::decode_url(&sig).unwrap().try_into().unwrap();
    // It is signed as whoever asks the home reads it.
    let said = Statement::signing_bytes(&key, until);
    VerifyingKey::from_bytes(home_key.as_bytes())
        .unwrap()
        .verify_strict(said.as_bytes(), &Signature::from_bytes(&sig))
        .unwrap();
    (home_key, until)
}

async fn refused(rig: &Rig, generation: u64, key: [u8; 32]) -> TellerRefusal {
    match rig.ask(vouch(generation, key)).await {
        Answer::Refused { why, sent: false } => why,
        other => panic!("{other:?}"),
    }
}

fn now() -> u64 {
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap();
    now.as_millis().try_into().unwrap()
}

#[test]
fn a_home_has_one_key_for_life_and_one_that_answers_in_each_opening() {
    run(async {
        const DAY: u64 = 24 * 60 * 60 * 1_000;
        let rig = Rig::new(None, &Authority::new());
        rig.open(3).await;
        let (its, until) = vouched(&rig, 3, drawn(1)).await;
        let left = until - now();
        assert!(
            (DAY - 60_000..=DAY).contains(&left),
            "{left} ms: for a device whose clock is hours fast too"
        );
        assert_eq!(vouched(&rig, 3, drawn(1)).await.0, its);
        assert_eq!(refused(&rig, 3, drawn(2)).await, TellerRefusal::AnotherKey);

        // A teller ends when nothing is asked of it. The next one knows both.
        let rig = rig.started_again().await;
        assert_eq!(refused(&rig, 3, drawn(2)).await, TellerRefusal::AnotherKey);
        assert_eq!(vouched(&rig, 3, drawn(1)).await.0, its);

        rig.open(4).await;
        assert_eq!(vouched(&rig, 4, drawn(2)).await.0, its);
        assert_eq!(
            refused(&rig, 3, drawn(1)).await,
            TellerRefusal::StaleGeneration
        );
    });
}
