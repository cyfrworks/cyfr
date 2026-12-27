// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! One key, one answer, for as long as the Gate keeps the key.

use sanctum::IDEMPOTENCY_RETENTION_MS;
use serde_json::json;

use super::support::*;

#[tokio::test]
async fn every_answer_is_given_again_and_nothing_is_drawn_twice() {
    let home = Home::new().await;
    let alice = &home.alice;
    let add = batch(home.own, 0, json!([note("a", "x")]));
    let applied = home.applies(alice, keyed("one", &add), None).await;
    let changed = home.applies(alice, keyed("two", &add), None).await;
    assert_eq!(changed.is("changed")["newer"][0]["what"], "there");
    home.draws(alice, home.own, json!([text("a", "y")])).await;
    home.forgets(alice, home.own).await;
    assert_eq!(home.applies(alice, keyed("one", &add), None).await, applied);
    assert_eq!(home.applies(alice, keyed("two", &add), None).await, changed);
    assert_eq!(home.revision(alice, home.own).await, 2);
    // Another call under the same key is refused.
    let other = batch(home.own, 0, json!([note("b", "x")]));
    assert_eq!(
        home.applies(alice, keyed("one", &other), None)
            .await
            .refused(),
        "idempotency_key_reused"
    );
}

#[tokio::test]
async fn a_key_that_is_free_again_is_another_call() {
    let home = Home::new().await;
    let add = batch(home.own, 0, json!([note("a", "x")]));
    home.applies(&home.alice, keyed("k", &add), None)
        .await
        .is("applied");
    home.clock.advance_ms(IDEMPOTENCY_RETENTION_MS + 1);
    let alice = home.alice_again().await;
    let again = home.applies(&alice, keyed("k", &add), None).await;
    assert_eq!(again.is("changed")["newer"][0]["what"], "there");
    // Its answer stands where the old one did.
    assert_eq!(home.applies(&alice, keyed("k", &add), None).await, again);
}

/// The Gate says that the call was answered, and what it was is kept no more.
#[tokio::test]
async fn an_answer_that_is_kept_no_more_is_uncertain_and_drawn_once() {
    let home = Home::new().await;
    let add = batch(home.own, 0, json!([note("a", "x")]));
    home.applies(&home.alice, keyed("k", &add), None)
        .await
        .is("applied");
    forgets(&home).await;
    let again = home.applies(&home.alice, keyed("k", &add), None).await;
    let why = again.0.unwrap_err();
    assert_eq!(
        (why.class, why.reason.as_str()),
        (prima::Class::Uncertain, "answer_lost")
    );
    assert_eq!(home.revision(&home.alice, home.own).await, 1);
}

/// The home stopped between the batch's commit and the Gate's word that it
/// ended: the batch stands, and nobody vouches for its answer.
#[tokio::test]
async fn a_call_whose_ending_was_never_written_is_uncertain_and_drawn_once() {
    let home = Home::new().await;
    let add = batch(home.own, 0, json!([note("a", "x")]));
    let gate = home.sanctum.gate();
    let call = gate
        .admit::<canvas::ops::CanvasApply>(&home.alice, keyed("k", &add))
        .await
        .unwrap();
    let drawn = canvas::ops::CanvasHandlers::apply(&home.canvas, call)
        .await
        .unwrap();
    assert!(matches!(
        drawn,
        canvas::ops::CanvasApplyAnswer::Applied { revision: 1, .. }
    ));
    let again = home.applies(&home.alice, keyed("k", &add), None).await;
    assert_eq!(again.refused(), "answer_lost");
    assert_eq!(home.node(&home.alice, home.own, "a").await["made"], 1);
    assert_eq!(home.revision(&home.alice, home.own).await, 1);
}

/// Lets go of every kept answer, as their time does.
async fn forgets(home: &Home) {
    canvas::testkit::forget_answers(home.sanctum.store(), home.athanor(&home.alice)).await;
}
