// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Where a turn may act: a seat says that its person may be in a thread, and
//! not that this turn was asked to act there.

use prima::ThreadRef;
use sanctum::Caller;
use serde_json::json;

use super::support::*;

/// What `caller` comes to in `thread`: reading, and drawing.
async fn comes_to(home: &Home, caller: &Caller, thread: ThreadRef, node: &str) -> [bool; 2] {
    let read = home.read(caller, json!({ "thread": thread })).await;
    let drew = home
        .apply(caller, batch(thread, 0, json!([note(node, "x")])))
        .await;
    for came in [&read, &drew] {
        if let Err(why) = &came.0 {
            // The same as of a thread there never was.
            assert_eq!(why.reason.as_str(), "not_found");
            assert_eq!(why.message, "There is nothing here.");
        }
    }
    [read.0.is_ok(), drew.0.is_ok()]
}

#[tokio::test]
async fn a_turn_acts_in_its_own_thread_and_beside_the_one_it_was_asked_beside() {
    let home = Home::new().await;
    let (alice, bob) = (&home.alice, &home.bob);
    let beside = home.turn(alice, 1, home.own, Some(home.shared));
    assert_eq!(comes_to(&home, &beside, home.own, "a").await, [true, true]);
    // What it read of its person's own would be said to others there.
    let there = home.read(&beside, json!({ "thread": home.shared })).await;
    assert_eq!(there.is("canvas")["revision"], 0);
    // Another thread of its person's, and another they sit in.
    assert_eq!(
        comes_to(&home, &beside, home.other, "b").await,
        [false, false]
    );
    assert_eq!(
        comes_to(&home, &beside, home.pair, "b").await,
        [false, false]
    );
    // One that was asked beside none reaches none.
    let alone = home.turn(alice, 2, home.other, None);
    assert_eq!(comes_to(&home, &alone, home.other, "c").await, [true, true]);
    assert_eq!(
        comes_to(&home, &alone, home.shared, "c").await,
        [false, false]
    );
    assert_eq!(comes_to(&home, &alone, home.own, "c").await, [false, false]);
    // A person goes wherever they sit, and into no thread of another's.
    for thread in [home.own, home.shared, home.pair] {
        assert_eq!(comes_to(&home, alice, thread, "d").await, [true, true]);
    }
    assert_eq!(comes_to(&home, bob, home.own, "e").await, [false, false]);
    assert_eq!(
        comes_to(&home, &home.carol, home.pair, "e").await,
        [false, false]
    );
    assert_eq!(comes_to(&home, bob, home.pair, "e").await, [true, true]);
}

/// Whether it may draw there is asked before anything is said of what it would
/// draw: a turn asked elsewhere is told no more by a batch that does not read.
#[tokio::test]
async fn a_batch_that_does_not_read_is_refused_for_where_it_goes_first() {
    let home = Home::new().await;
    let turn = home.turn(&home.alice, 1, home.own, Some(home.shared));
    let unread = |thread| batch(thread, 0, json!([note("a", "x"), note("a", "y")]));
    for (thread, reason) in [
        (home.own, "node_added_twice"),
        (home.shared, "node_added_twice"),
        (home.other, "not_found"),
        (home.pair, "not_found"),
    ] {
        let came = home.apply(&turn, unread(thread)).await;
        assert_eq!(came.refused(), reason, "{thread}");
    }
}

#[tokio::test]
async fn a_turn_that_ended_or_was_taken_over_comes_to_nothing() {
    let home = Home::new().await;
    let turn = home.turn(&home.alice, 1, home.own, Some(home.shared));
    home.apply(&turn, batch(home.own, 0, json!([note("a", "x")])))
        .await
        .is("applied");
    home.turns.end(&turn);
    for thread in [home.own, home.shared] {
        let read = home.read(&turn, json!({ "thread": thread })).await;
        let drew = home
            .apply(&turn, batch(thread, 0, json!([note("b", "x")])))
            .await;
        assert_eq!(
            (read.refused(), drew.refused()),
            ("execution_superseded".into(), "execution_superseded".into())
        );
    }
}

/// What the Gate said yes to is asked again in the transaction that writes.
#[tokio::test]
async fn a_right_that_ends_between_the_yes_and_the_write_writes_nothing() {
    let home = Home::new().await;
    let turn = home.turn(&home.alice, 1, home.own, Some(home.shared));
    let (turns, over) = (home.turns.clone(), turn.clone());
    let ends: Meanwhile = Box::new(move || Box::pin(async move { turns.end(&over) }));
    let call = raw(&batch(home.own, 0, json!([note("a", "x")])));
    assert_eq!(
        home.applies(&turn, call, Some(ends)).await.refused(),
        "execution_superseded"
    );
    // The same of a seat, and of a hand's.
    let sanctum = home.sanctum.clone();
    let (thread, bob) = (shared_id(home.shared), person_of(&home.bob));
    let leaves: Meanwhile = Box::new(move || {
        Box::pin(async move { sanctum::testing::unseat(&sanctum, thread, bob).await })
    });
    let call = raw(&batch(home.shared, 0, json!([note("a", "x")])));
    assert_eq!(
        home.applies(&home.bob, call.clone(), Some(leaves))
            .await
            .refused(),
        "not_found"
    );
    assert_eq!(home.revision(&home.alice, home.shared).await, 0);
    home.applies(&home.carol, call, None).await.is("applied");
}

#[tokio::test]
async fn an_archived_thread_is_read_and_takes_no_write() {
    let home = Home::new().await;
    home.draws(&home.alice, home.own, json!([note("a", "x")]))
        .await;
    let read = || home.read(&home.alice, json!({ "thread": home.own }));
    // Between the yes and the write, too.
    let (threads, own) = (home.threads.clone(), own_id(home.own));
    let archives: Meanwhile =
        Box::new(move || Box::pin(async move { threads.archives(own, true) }));
    let call = raw(&batch(home.own, 1, json!([text("a", "y")])));
    assert_eq!(
        home.applies(&home.alice, call.clone(), Some(archives))
            .await
            .refused(),
        "thread_archived"
    );
    assert_eq!(
        read().await.is("canvas")["nodes"][0]["is"]["note"]["text"],
        "x"
    );
    home.threads.archives(own_id(home.own), false);
    home.applies(&home.alice, call, None).await.is("applied");
    let nowhere = ThreadRef::Own(prima::ThreadId::mint(1, [9; 10]));
    assert_eq!(
        home.read(&home.alice, json!({ "thread": nowhere }))
            .await
            .refused(),
        "not_found"
    );
}

/// What a repeat is given is what a first call would be let have now.
#[tokio::test]
async fn a_repeat_is_let_in_as_a_first_call_is() {
    let home = Home::new().await;
    let turn = home.turn(&home.alice, 1, home.own, Some(home.shared));
    let drawn = batch(home.own, 0, json!([note("a", "x")]));
    let first = home.applies(&turn, keyed("k", &drawn), None).await;
    first.is("applied");
    // The same turn is given the same, with what it was read from.
    let again = home.applies(&turn, keyed("k", &drawn), None).await;
    assert_eq!(again, first);
    // Another turn of the same person that was asked elsewhere.
    let elsewhere = home.turn(&home.alice, 2, home.other, None);
    assert_eq!(
        home.applies(&elsewhere, keyed("k", &drawn), None)
            .await
            .refused(),
        "not_found"
    );
    let same_place = home.turn(&home.alice, 3, home.own, None);
    assert_eq!(
        home.applies(&same_place, keyed("k", &drawn), None).await,
        first
    );
    home.turns.end(&turn);
    assert_eq!(
        home.applies(&turn, keyed("k", &drawn), None)
            .await
            .refused(),
        "execution_superseded"
    );

    // A seat that was lost since.
    let there = batch(home.shared, 0, json!([note("a", "x")]));
    let first = home.applies(&home.bob, keyed("s", &there), None).await;
    first.is("applied");
    assert_eq!(
        home.applies(&home.bob, keyed("s", &there), None).await,
        first
    );
    home.unseats(home.shared, &home.bob).await;
    assert_eq!(
        home.applies(&home.bob, keyed("s", &there), None)
            .await
            .refused(),
        "not_found"
    );
    // Nor does the key answer for another person's.
    let other = home.applies(&home.carol, keyed("s", &there), None).await;
    assert_eq!(other.is("changed")["newer"][0]["what"], "there");
}

/// Nothing of a canvas is on the plane of a run.
#[tokio::test]
async fn a_run_has_no_canvas() {
    use canvas::ops::{CanvasAct, CanvasApply, CanvasAsset, CanvasRead, CanvasTell};
    use prima::{Operation, Plane, op::Door};
    for decl in [
        CanvasRead::DECL,
        CanvasApply::DECL,
        CanvasAct::DECL,
        CanvasAsset::DECL,
        CanvasTell::DECL,
    ] {
        assert!(!decl.planes.contains(&Plane::Run), "{}", decl.name);
        let on_turns =
            [name::<CanvasRead>(), name::<CanvasApply>()].contains(&decl.name.to_string());
        assert_eq!(
            decl.planes.contains(&Plane::Turn),
            on_turns,
            "{}",
            decl.name
        );
        let by_http = decl.name.to_string() == name::<CanvasAsset>();
        assert_eq!(decl.door == Door::Http, by_http, "{}", decl.name);
    }
}
