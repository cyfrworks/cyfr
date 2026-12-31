// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How often a test's gates let anyone ask: as often as they like, until a
//! test says otherwise.

use super::*;

#[tokio::test]
async fn a_tests_gates_count_nothing_until_a_test_says_someone_asked_too_often() {
    let rights = Rights::default();
    let gate = AllowGate {
        rights: rights.clone(),
        ..AllowGate::default()
    };
    let sanctum = gate.sanctum(Parts::default());
    let [me, other, _] = people().seated;
    let asks = async |sanctum: &Sanctum, caller: Caller, standing: StandingId| {
        let raw = RawCall::of(&json!({ "channel": standing })).unwrap();
        let gate = sanctum.gate();
        let admitted = gate.admit::<sanctum::ops::ChannelUpdate>(&caller, raw);
        admitted
            .await
            .map(drop)
            .map_err(|why| why.refusal().clone())
    };
    let standing = StandingId::mint(1, [1; 10]);
    for _ in 0..500 {
        asks(&sanctum, testing::person(me), standing).await.unwrap();
    }
    rights.too_often(me);
    let late = asks(&sanctum, testing::person(me), standing).await;
    let late = late.unwrap_err();
    assert_eq!((late.class, late.stage), (Class::RateLimited, Stage::Room));
    asks(&sanctum, testing::person(other), standing)
        .await
        .unwrap();
    // What takes authority away is refused to nobody for that.
    let raw = RawCall::of(&json!({ "channel": standing })).unwrap();
    let (gate, me) = (sanctum.gate(), testing::person(me));
    let revoked = gate.admit::<sanctum::ops::ChannelRevoke>(&me, raw).await;
    drop(revoked.unwrap());

    // A gate that refuses everyone does so as it was told, however often.
    let why = Refusal::from(arca::StoreError::Internal).at(Stage::Room);
    let sanctum = RefuseGate(why.clone()).sanctum(Parts::default());
    for _ in 0..500 {
        let refused = asks(&sanctum, me.clone(), standing).await;
        assert_eq!(refused, Err(why.clone()));
    }
}
