// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//! What is erased goes whole, and what a person shared stays with those they
//! shared it with.

use arca::{Delivery, Lane, OutboxRecord, ScopedTx as _, StoreError};
use canvas::testkit::{held, purges};
use prima::{Revision, ThreadRef};
use sanctum::testing::{erasing, purging};
use serde_json::{Value as Json, json};

use super::support::*;

/// Hands on what is owed until nothing is, and answers in how many commits.
async fn erases(home: &Home) -> usize {
    for commits in 0..100 {
        match purges(&home.canvas).await.unwrap() {
            Delivery::More(_) | Delivery::Passed(_) => {}
            Delivery::Idle => return commits,
            other => panic!("{other:?}"),
        }
    }
    panic!("it does not end")
}

/// `count` notes, the first of them `from`.
fn notes(from: usize, count: usize) -> Json {
    (from..from + count)
        .map(|nth| note(&format!("n{nth}"), "x"))
        .collect()
}

/// A picture that is brought in and shown.
async fn shows(home: &Home, thread: ThreadRef) {
    let seen = home.writes(&home.alice, "data/p.png", png(8, 8)).await;
    let ops = json!([{ "bring": { "asset": "p", "file": "data/p.png", "seen": seen } },
        { "add": { "node": "i", "is": { "image": { "asset": "p", "says": "It" } } } }]);
    home.draws(&home.alice, thread, ops).await;
}

#[tokio::test]
async fn an_athanor_that_is_erased_leaves_only_what_it_shared() {
    let home = Home::new().await;
    // More rows than one transaction deletes.
    for thread in [home.own, home.other] {
        for from in [0, 250] {
            home.draws(&home.alice, thread, notes(from, 250)).await;
        }
    }
    shows(&home, home.shared).await;
    let whose = (home.athanor(&home.alice), person_of(&home.bob));
    let counted = async || {
        let mut counted = Vec::new();
        for thread in [home.own, home.other, home.shared] {
            counted.push(held(home.sanctum.store(), whose, thread).await);
        }
        counted
    };
    let before = counted().await;
    assert!(before[0] > 500 && before[1] > 500 && before[2] > 0);
    purging(&home.sanctum, person_of(&home.alice)).await;
    assert!(erases(&home).await >= 2);
    assert_eq!(counted().await, [0, 0, before[2]]);
    // What she put where others read is that thread's.
    let whole = json!({ "thread": home.shared, "of": { "nodes": ["i"] } });
    let read = home.read(&home.bob, whole).await.is("canvas");
    let (by, blob) = (
        &read["nodes"][0]["by"]["person"],
        &read["assets"][0]["blob"],
    );
    assert_eq!(by, &json!(person_of(&home.alice)));
    let piece = json!({ "thread": home.shared, "blob": blob });
    home.asset(&home.bob, piece).await.is("piece");
}

#[tokio::test]
async fn a_thread_that_is_erased_takes_its_canvas_and_no_other() {
    let home = Home::new().await;
    shows(&home, home.shared).await;
    shows(&home, home.pair).await;
    let (thread, bob) = (shared_id(home.shared), person_of(&home.bob));
    erasing(&home.sanctum, thread).await;
    let owed = home.sanctum.store().write(Lane::Control, move |tx| {
        let seat = arca::testkit::seated(tx, thread, bob);
        tx.shared(&seat).emit(OutboxRecord {
            kind: sanctum::SHARED_THREAD_PURGING,
            source_id: thread.to_string(),
            source_revision: Revision(1),
            payload: Json::Null,
        })
    });
    let owed: Result<_, StoreError> = owed.await;
    owed.unwrap();
    erases(&home).await;
    let whose = (home.athanor(&home.alice), bob);
    let [there, other] = [home.shared, home.pair].map(|it| held(home.sanctum.store(), whose, it));
    let (there, other) = (there.await, other.await);
    assert!(there == 0 && other > 0, "{there} {other}");
}
