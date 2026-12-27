// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//! Who has a canvas open, and where on it they are.

use std::time::Duration;

use canvas::ops::canvas::Present;
use prima::ThreadRef;
use sanctum::{Caller, Event, Source};
use serde_json::{Value as Json, json};

use super::support::*;

type Screen = Source<Event<Present>>;

/// The next item, with the time standing still while nothing happens.
async fn next(screen: &mut Screen) -> Json {
    let next = tokio::time::timeout(Duration::from_secs(60), screen.next()).await;
    let item = next.expect("something is told").expect("it goes on").data;
    let told = serde_json::to_value(&item).unwrap();
    assert!(told.to_string().len() <= 65_536);
    told
}

/// Opens a screen, and answers it with its number and everyone it was told
/// of up to `done`.
async fn opens(home: &Home, caller: &Caller, thread: ThreadRef) -> (Screen, u64, Vec<Json>) {
    let mut screen = home.presence(caller, thread).await.unwrap();
    let (mut you, mut there) = (None, Vec::new());
    loop {
        let item = next(&mut screen).await;
        you = you.or(item["you"].as_u64());
        assert_eq!(item["left"], json!([]));
        there.extend(item["here"].as_array().unwrap().iter().cloned());
        if item["done"] == true {
            return (screen, you.expect("the first item says whose"), there);
        }
    }
}

async fn tells(home: &Home, caller: &Caller, thread: ThreadRef, screen: u64, now: Json) -> Came {
    home.tell(
        caller,
        json!({ "thread": thread, "screen": screen, "now": now }),
    )
    .await
}

fn cursor(x: i64) -> Json {
    json!({ "cursor": { "board": { "x": x, "y": 0 } } })
}

/// The longest thing a screen says of where it is, at `nodes`.
fn at_most(nodes: &[String]) -> Json {
    let far = -9_999_999_999_i64;
    let at = json!({ "x": far, "y": far, "z": far });
    let turn = json!({ "x": -359_999, "y": -359_999, "z": -359_999 });
    let rect = json!({ "x": -999_999, "y": -999_999, "w": 19_999, "h": 19_999 });
    let drags = nodes.iter().take(16).map(|node| {
        let pose = json!({ "at": at, "turn": turn, "scale": 999_999 });
        json!({ "node": node, "pose": pose, "rect": rect })
    });
    let now = json!({ "picked": nodes, "drags": drags.collect::<Vec<_>>() });
    let long = now.to_string().len();
    assert!((6 * 1024..=8 * 1024).contains(&long), "{long}");
    now
}

#[tokio::test(start_paused = true)]
async fn whoever_opens_a_canvas_is_there_until_they_close_it() {
    let home = Home::new().await;
    let (mut alices, alice, there) = opens(&home, &home.alice, home.shared).await;
    assert!(there.is_empty());
    let (bobs, bob, there) = opens(&home, &home.bob, home.shared).await;
    let expected = json!([{ "person": person_of(&home.alice), "screen": alice, "now": {} }]);
    assert_eq!(json!(there), expected);
    let item = next(&mut alices).await;
    assert_eq!(
        item["here"],
        json!([{ "person": person_of(&home.bob), "screen": bob, "now": {} }])
    );
    assert_eq!((item.get("you"), item.get("done")), (None, None));
    tells(&home, &home.bob, home.shared, bob, cursor(5))
        .await
        .is("told");
    assert_eq!(next(&mut alices).await["here"][0]["now"], cursor(5));
    drop(bobs);
    assert_eq!(
        next(&mut alices).await,
        json!({ "here": [], "left": [bob] })
    );
    // Its number is nobody's any more.
    assert_eq!(
        tells(&home, &home.bob, home.shared, bob, cursor(6))
            .await
            .refused(),
        "not_found"
    );
}

/// A screen is spoken for by the session that opened it and by no other.
#[tokio::test(start_paused = true)]
async fn nobody_speaks_for_another_s_screen() {
    let home = Home::new().await;
    let (_alices, alice, _) = opens(&home, &home.alice, home.shared).await;
    tells(&home, &home.alice, home.shared, alice, cursor(1))
        .await
        .is("told");
    let again = home.alice_again().await;
    for (caller, thread) in [
        (&home.bob, home.shared),
        (&again, home.shared),
        (&home.alice, home.pair),
    ] {
        assert_eq!(
            tells(&home, caller, thread, alice, cursor(2))
                .await
                .refused(),
            "not_found"
        );
    }
    let turn = home.turn(&home.alice, 1, home.own, Some(home.shared));
    assert_eq!(
        tells(&home, &turn, home.shared, alice, cursor(2))
            .await
            .refused(),
        "not_offered_here"
    );
    home.unseats(home.shared, &home.alice).await;
    assert_eq!(
        tells(&home, &home.alice, home.shared, alice, cursor(2))
            .await
            .refused(),
        "not_found"
    );
}

/// It holds numbers and the ids of nodes there are, and nothing else.
#[tokio::test(start_paused = true)]
async fn what_is_not_on_the_canvas_is_not_passed_on() {
    let home = Home::new().await;
    home.draws(
        &home.alice,
        home.shared,
        json!([note("n", "x"), { "add": { "node": "s", "is": { "scene": {} } } }]),
    )
    .await;
    let (mut alices, ..) = opens(&home, &home.alice, home.shared).await;
    let (_bobs, bob, _) = opens(&home, &home.bob, home.shared).await;
    next(&mut alices).await;
    let point = json!({ "x": 0, "y": 0, "z": 0 });
    let now = json!({
        "cursor": { "scene": { "scene": "s", "point": point } }, "picked": ["n", "whisper", "s"],
        "drags": [{ "node": "n", "rect": { "x": 1 } }, { "node": "whisper" }], "moves": { "node": "whisper", "value": 1 },
        "view": { "scene": { "scene": "whisper", "eye": point, "looks_at": point } } });
    tells(&home, &home.bob, home.shared, bob, now)
        .await
        .is("told");
    let passed = next(&mut alices).await["here"][0]["now"].clone();
    let expected = json!({ "cursor": { "scene": { "scene": "s", "point": point } }, "picked": ["n", "s"], "drags": [{ "node": "n", "rect": { "x": 1 } }] });
    assert_eq!(passed, expected);
}

#[tokio::test(start_paused = true)]
async fn a_silent_screen_has_left_and_is_there_again_with_its_next_word() {
    let home = Home::new().await;
    let (mut alices, alice, _) = opens(&home, &home.alice, home.shared).await;
    let (_bobs, bob, _) = opens(&home, &home.bob, home.shared).await;
    next(&mut alices).await;
    let before = tokio::time::Instant::now();
    assert_eq!(next(&mut alices).await["left"], json!([bob]));
    assert!(before.elapsed() >= Duration::from_secs(14));
    tells(&home, &home.bob, home.shared, bob, cursor(1))
        .await
        .is("told");
    assert_eq!(next(&mut alices).await["here"][0]["screen"], json!(bob));
    // Whoever opens it now is told of nobody who is silent.
    let (_, _, there) = opens(&home, &home.carol, home.shared).await;
    assert!(
        there.iter().all(|it| it["screen"] != json!(alice)),
        "{there:?}"
    );
}

/// At most ten a second, each with the newest of whoever moved.
#[tokio::test(start_paused = true)]
async fn a_reader_is_told_the_newest_and_not_each_step() {
    let home = Home::new().await;
    let (mut alices, ..) = opens(&home, &home.alice, home.shared).await;
    let (_bobs, bob, _) = opens(&home, &home.bob, home.shared).await;
    next(&mut alices).await;
    let begun = tokio::time::Instant::now();
    for x in 0..15 {
        tells(&home, &home.bob, home.shared, bob, cursor(x))
            .await
            .is("told");
    }
    assert_eq!(next(&mut alices).await["here"][0]["now"], cursor(14));
    assert!(begun.elapsed() >= Duration::from_millis(99));
    // What comes faster than a screen is heard is dropped, and said to be
    // told all the same.
    for x in 0..60 {
        tells(&home, &home.bob, home.shared, bob, cursor(100 + x))
            .await
            .is("told");
    }
    let last = next(&mut alices).await["here"][0]["now"]["cursor"]["board"]["x"]
        .as_i64()
        .unwrap();
    assert!((100..125).contains(&last), "{last}");
    let now = at_most(&(0..32).map(|nth| format!("{nth:0>64}")).collect::<Vec<_>>());
    tells(&home, &home.bob, home.shared, bob, now)
        .await
        .is("told");
}

/// Two people's screens at their largest, which are more than one item holds,
/// as a stream opens, with one moving and one leaving before `done`.
#[tokio::test(start_paused = true)]
async fn everyone_who_is_there_is_told_once_before_done_and_what_changes_after() {
    let home = Home::new().await;
    let nodes: Vec<String> = (0..32).map(|nth| format!("{nth:0>64}")).collect();
    let ops: Vec<Json> = nodes.iter().map(|it| note(it, "x")).collect();
    home.draws(&home.alice, home.shared, json!(ops)).await;
    let now = at_most(&nodes);
    let mut screens = Vec::new();
    let all = [&home.alice, &home.bob];
    for nth in 0..16 {
        let caller = all[nth % 2];
        let screen = home.presence(caller, home.shared).await.unwrap();
        screens.push((caller, screen));
    }
    // A person has so many, and no more.
    let ninth = home.presence(&home.alice, home.shared).await.err().unwrap();
    assert_eq!(
        (ninth.class, ninth.reason.as_str()),
        (prima::Class::RateLimited, "too_many_screens")
    );
    let mut ids = Vec::new();
    for (caller, screen) in &mut screens {
        let you = next(screen).await["you"].as_u64().unwrap();
        tells(&home, caller, home.shared, you, now.clone())
            .await
            .is("told");
        ids.push(you);
    }
    let mut carols = home.presence(&home.carol, home.shared).await.unwrap();
    // One moves, and one leaves, before the first item is taken.
    tells(&home, screens[0].0, home.shared, ids[0], cursor(9))
        .await
        .is("told");
    drop(screens.pop());
    let (mut there, mut you, mut items) = (Vec::new(), 0, 0);
    loop {
        let item = next(&mut carols).await;
        items += 1;
        you += u64::from(item.get("you").is_some());
        assert_eq!(item["left"], json!([]));
        there.extend(
            item["here"]
                .as_array()
                .unwrap()
                .iter()
                .map(|it| it["screen"].as_u64().unwrap()),
        );
        if item["done"] == true {
            break;
        }
    }
    there.sort_unstable();
    let mut expected = ids.clone();
    expected.sort_unstable();
    assert_eq!((there, you), (expected, 1));
    assert!(items > 1);
    let after = next(&mut carols).await;
    assert_eq!(
        (&after["left"], &after["here"][0]["now"]),
        (&json!([ids[15]]), &cursor(9))
    );
}

#[tokio::test(start_paused = true)]
async fn a_seat_that_is_lost_ends_the_screen_with_the_stream() {
    let home = Home::new().await;
    let (mut alices, ..) = opens(&home, &home.alice, home.shared).await;
    let (mut bobs, bob, _) = opens(&home, &home.bob, home.shared).await;
    next(&mut alices).await;
    leaves(&home, &home.bob).await;
    let ended = tokio::time::timeout(Duration::from_secs(60), bobs.next())
        .await
        .unwrap();
    assert!(ended.is_none());
    drop(bobs);
    assert_eq!(next(&mut alices).await["left"], json!([bob]));
    assert_eq!(
        home.presence(&home.bob, home.shared)
            .await
            .err()
            .unwrap()
            .reason
            .as_str(),
        "not_found"
    );
}

async fn leaves(home: &Home, caller: &Caller) {
    use sanctum::ops::{SharedThreadHandlers, SharedThreadRemove};
    let args = json!({ "thread": home.shared, "person": person_of(caller) });
    let gate = home.sanctum.gate();
    let call = gate
        .admit::<SharedThreadRemove>(caller, raw(&args))
        .await
        .unwrap();
    SharedThreadHandlers::remove(&*home.sanctum, call)
        .await
        .unwrap();
}
