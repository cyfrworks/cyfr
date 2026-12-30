// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person does with a control, and who hears of it.

use arca::Lane;
use canvas::ops::CanvasApply;
use canvas::testkit::ByHand;
use prima::{Revision, ThreadRef};
use sanctum::Caller;
use serde_json::{Value as Json, json};

use super::support::*;

fn button(node: &str) -> Json {
    json!({ "add": { "node": node, "is": { "button": { "label": "Ship it" } } } })
}

fn slider(node: &str, tells: bool) -> Json {
    json!({ "add": { "node": node, "is": { "slider": { "label": "How far", "least": 0, "most": 10, "tells": tells } } } })
}

async fn act(home: &Home, caller: &Caller, thread: ThreadRef, node: &str, did: Json) -> Came {
    let seen = home.node(caller, thread, node).await["face"].clone();
    home.acts(
        caller,
        raw(&json!({ "thread": thread, "node": node, "seen": seen, "did": did })),
    )
    .await
}

/// What Alice's Aqua is owed of `revision`, taken as its wake does.
async fn takes(home: &Home, revision: u64) -> Option<canvas::Told> {
    let (canvas, own, athanor) = (
        home.canvas.clone(),
        own_id(home.own),
        home.athanor(&home.alice),
    );
    let taken = home.sanctum.store().write(Lane::Normal, move |tx| {
        let rows = tx.athanor(&arca::testkit::athanor(tx, athanor));
        canvas.take_told(&rows, own, Revision(revision))
    });
    taken.await.unwrap()
}

/// Nobody presses anything for a person. What was done with a control is
/// written by a hand alone (`Drawn::by_hand`), wherever that is, and the call
/// of a turn has none: neither one that the Gate lets it make, nor this one,
/// which it does not.
#[tokio::test]
async fn a_turn_has_no_hand_to_press_with() {
    let home = Home::new().await;
    let drawn = home.draws(&home.alice, home.own, json!([button("b")]));
    drawn.await;
    let turn = home.turn(&home.alice, 1, home.own, None);
    assert_eq!(
        act(&home, &turn, home.own, "b", json!({ "pressed": {} }))
            .await
            .refused(),
        "not_offered_here"
    );
    let gate = home.sanctum.gate();
    for (caller, has_one) in [(&turn, false), (&home.alice, true)] {
        let call =
            gate.admit::<CanvasApply>(caller, raw(&batch(home.own, 1, json!([note("n", "x")]))));
        assert_eq!(ByHand::of(&call.await.unwrap()).is_some(), has_one);
    }
}

#[tokio::test]
async fn a_press_answers_what_was_on_the_screen() {
    let home = Home::new().await;
    home.draws(&home.alice, home.own, json!([button("b")]))
        .await;
    let seen = home.node(&home.alice, home.own, "b").await["face"].clone();
    let press = |seen: &Json| {
        raw(&json!({ "thread": home.own, "node": "b", "seen": seen, "did": { "pressed": {} } }))
    };
    let pressed = home.acts(&home.alice, press(&seen)).await.is("acted");
    assert_eq!(pressed, json!({ "revision": 2, "told": true }));
    // It says something else by now.
    home.draws(
        &home.alice,
        home.own,
        json!([{ "set": { "node": "b", "to": { "button": { "label": "Delete" } } } }]),
    )
    .await;
    assert_eq!(
        home.acts(&home.alice, press(&seen)).await.is("changed"),
        json!({ "revision": 3 })
    );
    home.draws(
        &home.alice,
        home.own,
        json!([{ "remove": "b" }, note("n", "x")]),
    )
    .await;
    assert_eq!(
        home.acts(&home.alice, press(&seen)).await.is("changed"),
        json!({ "revision": 4 })
    );
    // Nothing of those was kept or told.
    assert!(takes(&home, 2).await.is_some());
    assert!(takes(&home, 3).await.is_none() && takes(&home, 4).await.is_none());
}

/// It says what the person read when they pressed it, whatever became of the
/// control, and once.
#[tokio::test]
async fn what_is_told_is_what_was_read_and_is_told_once() {
    let home = Home::new().await;
    let turn = home.turn(&home.alice, 1, home.own, None);
    home.apply(&turn, batch(home.own, 0, json!([button("b")])))
        .await
        .is("applied");
    assert_eq!(
        act(&home, &home.alice, home.own, "b", json!({ "pressed": {} }))
            .await
            .is("acted")["told"],
        true
    );
    home.draws(&home.alice, home.own, json!([{ "remove": "b" }]))
        .await;
    for nth in 0..4 {
        home.draws(
            &home.alice,
            home.own,
            json!([note(&format!("n{nth}"), "x")]),
        )
        .await;
    }
    home.forgets(&home.alice, home.own).await;
    let told = takes(&home, 2).await.unwrap();
    assert_eq!(
        (told.label.as_str(), told.kind.as_str(), &told.said),
        ("Ship it", "button", &canvas::Said::Pressed)
    );
    // Its Aqua drew it, and what that had read is what is told.
    assert_eq!(
        (told.person, told.drawn_by, told.drawn_by_hand),
        (person_of(&home.alice), person_of(&home.alice), false)
    );
    assert!(told.source_scopes.contains(&home.scope(&home.alice)));
    assert!(takes(&home, 2).await.is_none());
}

#[tokio::test]
async fn a_slider_writes_its_value_and_tells_where_it_says_so() {
    let home = Home::new().await;
    home.draws(
        &home.alice,
        home.own,
        json!([slider("quiet", false), slider("loud", true)]),
    )
    .await;
    let moved = act(&home, &home.alice, home.own, "quiet", json!({ "moved": 7 }))
        .await
        .is("acted");
    assert_eq!(moved, json!({ "revision": 2, "told": false }));
    let quiet = home.node(&home.alice, home.own, "quiet").await;
    assert_eq!(
        (&quiet["is"]["slider"]["value"], &quiet["acted"]),
        (&json!(7), &json!({ "people": 1, "last": 2 }))
    );
    assert_eq!(
        act(&home, &home.alice, home.own, "loud", json!({ "moved": 3 }))
            .await
            .is("acted")["told"],
        true
    );
    assert!(takes(&home, 2).await.is_none() && takes(&home, 3).await.is_some());
    // It is undone like any other write.
    home.draws(&home.alice, home.own, json!([{ "undo": 2 }]))
        .await;
    assert_eq!(
        home.node(&home.alice, home.own, "quiet").await["is"]["slider"].get("value"),
        None
    );
    // One that is locked is moved by nobody.
    home.draws(
        &home.alice,
        home.own,
        json!([{ "set": { "node": "loud", "locked": true } }]),
    )
    .await;
    act(&home, &home.alice, home.own, "loud", json!({ "moved": 4 }))
        .await
        .is("changed");
    assert_eq!(
        home.node(&home.alice, home.own, "loud").await["is"]["slider"]["value"],
        3
    );
}

/// Whoever wrote anything last of what a control is made of drew it: how far
/// it goes, by how much and in what is as much of it as what it is called.
#[tokio::test]
async fn whoever_shaped_a_control_last_is_told_to_have_drawn_it() {
    let home = Home::new().await;
    let turn = home.turn(&home.alice, 1, home.own, None);
    home.apply(&turn, batch(home.own, 0, json!([slider("s", true)])))
        .await
        .is("applied");
    let set = |is: Json| json!([{ "set": { "node": "s", "to": { "slider": is } } }]);
    for (nth, shapes) in [
        json!({ "least": -4 }),
        json!({ "most": 20 }),
        json!({ "step": 2 }),
        json!({ "decimals": 1 }),
        json!({ "unit": "mm" }),
        json!({ "tells": true }),
    ]
    .into_iter()
    .enumerate()
    {
        let base = home.revision(&home.alice, home.own).await;
        let label = set(json!({ "label": format!("How far, {nth}") }));
        home.apply(&turn, batch(home.own, base, label))
            .await
            .is("applied");
        for is_hand in [false, true] {
            if is_hand {
                home.draws(&home.alice, home.own, set(shapes.clone())).await;
            }
            let moved = act(&home, &home.alice, home.own, "s", json!({ "moved": 4 })).await;
            let at = moved.is("acted")["revision"].as_u64().unwrap();
            let told = takes(&home, at).await.unwrap();
            assert_eq!(told.drawn_by_hand, is_hand, "{shapes}");
        }
    }
}

/// What a control moves is as much of its face: whoever wrote how far that
/// goes, or in what, drew it. Whoever moves it, or writes its value, did not.
#[tokio::test]
async fn whoever_shaped_what_a_control_moves_is_told_to_have_drawn_it() {
    let home = Home::new().await;
    let turn = home.turn(&home.alice, 1, home.own, None);
    let gap = |value: u64, unit: &str| json!([{ "key": "gap", "value": value, "decimals": 1, "unit": unit }]);
    let model = json!({ "add": { "node": "m", "at": { "inside": "s" }, "is": { "model": {
        "recipe": { "made_with": "g", "source": "" }, "params": gap(25, "mm") } } } });
    let scene = json!({ "add": { "node": "s", "is": { "scene": {} } } });
    let moves = json!({ "label": "Gap", "tells": true, "moves": { "node": "m", "param": "gap" } });
    let slider = json!({ "add": { "node": "gap", "is": { "slider": moves } } });
    home.apply(&turn, batch(home.own, 0, json!([scene, model, slider])))
        .await
        .is("applied");
    let set =
        |params: Json| json!([{ "set": { "node": "m", "to": { "model": { "params": params } } } }]);
    let moved = async |value: u64| {
        let did = json!({ "moved": value });
        let moved = act(&home, &home.alice, home.own, "gap", did).await;
        let at = moved.is("acted")["revision"].as_u64().unwrap();
        takes(&home, at).await.unwrap().drawn_by_hand
    };
    // However often she moves it, and where she writes that it stands.
    assert_eq!([moved(30).await, moved(31).await], [false, false]);
    let stands = json!([{ "key": "gap", "value": 40 }]);
    home.draws(&home.alice, home.own, set(stands)).await;
    assert!(!moved(41).await);
    home.draws(&home.alice, home.own, set(gap(41, "cm"))).await;
    assert_eq!([moved(42).await, moved(43).await], [true, true]);
    // Her Aqua writes the unit anew, and has drawn it again.
    let base = home.revision(&home.alice, home.own).await;
    home.apply(&turn, batch(home.own, base, set(gap(43, "mm"))))
        .await
        .is("applied");
    assert!(!moved(44).await);
}

/// A slider that moves a parameter is told in its unit and by its digits,
/// and so from whatever those were written from.
#[tokio::test]
async fn what_a_slider_moves_is_told_from_what_that_was_written_from() {
    let home = Home::new().await;
    let turn = home.turn(&home.alice, 1, home.own, None);
    let lent = home.scope(&home.bob);
    home.drew_on(&turn, &[lent]);
    let params = json!([{ "key": "gap", "value": 25, "decimals": 1, "unit": "mm" }]);
    let model = json!({ "add": { "node": "m", "at": { "inside": "s" }, "is": { "model": {
        "recipe": { "made_with": "g", "source": "" }, "params": params } } } });
    let scene = json!({ "add": { "node": "s", "is": { "scene": {} } } });
    let drawn = batch(home.own, 0, json!([scene, model]));
    home.apply(&turn, drawn).await.is("applied");
    let moves = json!({ "label": "Gap", "tells": true, "moves": { "node": "m", "param": "gap" } });
    let slider = json!({ "add": { "node": "gap", "is": { "slider": moves } } });
    home.draws(&home.alice, home.own, json!([slider])).await;
    act(&home, &home.alice, home.own, "gap", json!({ "moved": 30 }))
        .await
        .is("acted");
    let told = takes(&home, 3).await.unwrap();
    let said = canvas::Said::Moved {
        value: 30,
        decimals: 1,
        unit: "mm".to_owned(),
    };
    assert_eq!((&told.said, told.drawn_by_hand), (&said, true));
    assert!(told.source_scopes.contains(&lent));
}

/// Nobody's Aqua is started by a press where others read: it stands on the
/// node, attributed, and whoever is asked beside the thread reads it.
#[tokio::test]
async fn a_press_in_a_shared_thread_stands_and_wakes_nobody() {
    let home = Home::new().await;
    home.draws(
        &home.alice,
        home.shared,
        json!([button("b"), slider("s", true)]),
    )
    .await;
    // It rises with each record that somebody's Aqua is owed.
    let owed = home.sanctum.store().signal(arca::Head::of(canvas::ACTED));
    let before = *owed.borrow();
    for caller in [&home.bob, &home.carol, &home.bob] {
        let pressed = act(&home, caller, home.shared, "b", json!({ "pressed": {} })).await;
        assert_eq!(pressed.is("acted")["told"], false);
    }
    assert_eq!(
        act(&home, &home.bob, home.shared, "s", json!({ "moved": 1 }))
            .await
            .is("acted")["told"],
        false
    );
    assert_eq!(*owed.borrow(), before);
    home.draws(&home.alice, home.own, json!([button("b")]))
        .await;
    act(&home, &home.alice, home.own, "b", json!({ "pressed": {} }))
        .await
        .is("acted");
    assert_ne!(*owed.borrow(), before);
    let turn = home.turn(&home.alice, 1, home.own, Some(home.shared));
    let acts = home
        .read(
            &turn,
            json!({ "thread": home.shared, "of": { "acts": "b" } }),
        )
        .await
        .is("acts");
    let acts = acts["acts"].as_array().unwrap().clone();
    let mut by: Vec<_> = acts
        .iter()
        .map(|it| (it["person"].clone(), it["revision"].clone()))
        .collect();
    by.sort_by_key(|it| it.1.as_u64());
    assert_eq!(
        by,
        [
            (json!(person_of(&home.carol)), json!(3)),
            (json!(person_of(&home.bob)), json!(4))
        ]
    );
    let b = home.node(&home.alice, home.shared, "b").await;
    assert_eq!(b["acted"], json!({ "people": 2, "last": 4 }));
    // Whoever pressed it did not draw it.
    assert_eq!(b["by"]["person"], json!(person_of(&home.alice)));
}

#[tokio::test]
async fn acts_go_with_their_control_and_come_back_with_it() {
    let home = Home::new().await;
    home.draws(&home.alice, home.own, json!([button("b")]))
        .await;
    act(&home, &home.alice, home.own, "b", json!({ "pressed": {} }))
        .await
        .is("acted");
    let count = || async {
        let acts = home
            .read(
                &home.alice,
                json!({ "thread": home.own, "of": { "acts": "b" } }),
            )
            .await;
        acts.is("acts")["acts"].as_array().unwrap().len()
    };
    assert_eq!(count().await, 1);
    // A turn that read before does not remove what was used since.
    let turn = home.turn(&home.alice, 1, home.own, None);
    let removes = home
        .apply(&turn, batch(home.own, 1, json!([{ "remove": "b" }])))
        .await;
    assert_eq!(removes.is("changed")["newer"][0]["what"], "acted");
    home.draws(&home.alice, home.own, json!([{ "remove": "b" }]))
        .await;
    home.draws(&home.alice, home.own, json!([button("b")]))
        .await;
    // Another button of its name was used by nobody.
    assert_eq!(
        (
            count().await,
            home.node(&home.alice, home.own, "b").await.get("acted")
        ),
        (0, None)
    );
    home.draws(&home.alice, home.own, json!([{ "remove": "b" }]))
        .await;
    home.draws(&home.alice, home.own, json!([{ "undo": 3 }]))
        .await;
    assert_eq!(count().await, 1);
}

#[tokio::test]
async fn an_act_is_kept_under_its_key_and_is_a_person_s_alone() {
    let home = Home::new().await;
    home.draws(&home.alice, home.own, json!([button("b")]))
        .await;
    let seen = home.node(&home.alice, home.own, "b").await["face"].clone();
    let press = json!({ "thread": home.own, "node": "b", "seen": seen, "did": { "pressed": {} } });
    let first = home.acts(&home.alice, keyed("k", &press)).await;
    first.is("acted");
    assert_eq!(home.acts(&home.alice, keyed("k", &press)).await, first);
    assert_eq!(home.revision(&home.alice, home.own).await, 2);
    let turn = home.turn(&home.alice, 1, home.own, None);
    assert_eq!(
        home.acts(&turn, raw(&press)).await.refused(),
        "not_offered_here"
    );
    assert_eq!(
        home.acts(&home.bob, raw(&press)).await.refused(),
        "not_found"
    );
}
