// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A device's calls behind the Gates of a test, which let everyone in or
//! nobody: whoever writes a device's channel is answered as by a home.

use prima::json as wire;
use sanctum::device::proof::Challenge;
use sanctum::ops::{SessionHandlers, SessionUnlock};
use sanctum::testing::{alice, connected};

use super::*;

async fn unlocks(
    home: &Arc<Sanctum>,
    caller: &Caller,
    args: serde_json::Value,
) -> Result<serde_json::Value, Class> {
    let first = home.clone();
    let answered = home.gate().answer::<SessionUnlock>(
        caller,
        raw(args),
        move |call| Box::pin(async move { first.unlock(call).await }),
        sanctum::unrepeatable,
    );
    let answered = answered.await.map_err(|why| why.class())?;
    Ok(serde_json::from_str(answered.get()).unwrap())
}

#[tokio::test]
async fn a_gate_that_lets_everyone_in_lets_a_device_unlock() {
    let home = Arc::new(AllowGate::default().sanctum(Parts::default()));
    let (alice, me) = (alice(), people().seated[0]);
    let device = connected(me, &alice);
    let caller = Caller::from(device.clone());
    let begun = unlocks(&home, &caller, json!({})).await.unwrap();
    let challenge = wire::read(begun["challenge"].to_string().as_bytes()).unwrap();
    let proof = alice.device_proves(&Challenge::read(&challenge).unwrap());
    let proof: serde_json::Value = serde_json::from_str(&wire::write(&proof.to_json())).unwrap();
    let ticket = unlocks(&home, &caller, json!({ "proof": proof })).await;
    assert!(ticket.unwrap()["ticketed"]["ticket"].is_string());
    // A session's own call is no device's, whoever lets it in.
    let session = unlocks(&home, &testing::person(me), json!({})).await;
    assert_eq!(session, Err(Class::Forbidden));
    // And a channel that closed calls no more.
    home.devices().closed(&device).await.unwrap();
    let over = unlocks(&home, &caller, json!({})).await;
    assert_eq!(over, Err(Class::Unauthenticated));
}

#[tokio::test]
async fn a_gate_that_lets_nobody_in_refuses_a_devices_call() {
    let no = Refusal::new(Class::Conflict, prima::Reason::new("test_says_no"), "No.");
    let home = Arc::new(RefuseGate(no).sanctum(Parts::default()));
    let device = connected(people().seated[0], &alice());
    let refused = unlocks(&home, &device.into(), json!({})).await;
    assert_eq!(refused, Err(Class::Conflict));
}
