// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person does with a control of a canvas: in a thread of their own
//! their Aqua is told, once, in the words they had in front of them, and
//! answers. Where others read it, nobody's is.

use aqua::testkit::delivers;
use arca::Delivery;
use canvas::ops::{
    CanvasAct, CanvasActAnswer, CanvasApply, CanvasApplyAnswer, CanvasHandlers, CanvasRead,
    CanvasReadAnswer,
};
use opus::RunState;
use opus::testkit::Scripted;
use prima::{Catalog, Class, Generation, ScopeId, ScopeSet, ThreadId, ThreadRef};
use sanctum::testing::{self, Parts, athanor_of, people};
use sanctum::{Caller, TurnClaim};
use serde_json::{Value, json};

use super::assistant::{admitted, hears, workspace, written_from};
use super::turns::{
    Home, calls, ended, home_with, lines, me, raw, says, turn, turns_of, until_it_waits,
};

fn home(script: Scripted) -> Home {
    let parts = Parts {
        catalog: canvas::ops::declare(Catalog::default()),
        ..Parts::default()
    };
    home_with(script, parts, None)
}

pub(super) fn controls() -> Value {
    json!([
        { "add": { "node": "go", "is": { "button": { "label": "Go \"now\"" } } } },
        { "add": { "node": "trip", "is": { "form": { "title": "Trip", "send": "Send", "fields": [
            { "key": "to", "label": "Where to?", "asks": "words" },
            { "key": "sure", "label": "Sure?", "asks": "yes_or_no" },
        ] } } } },
        { "add": { "node": "width", "is": { "slider": { "label": "Width", "least": 0, "most": 500,
            "step": 5, "decimals": 1, "unit": "mm", "tells": true } } } },
        { "add": { "node": "quiet", "is": { "toggle": { "label": "Lights" } } } },
    ])
}

/// `me` draws `ops` on `thread` as it is now.
pub(super) async fn draws(home: &Home, thread: ThreadRef, base: u64, ops: Value) {
    let args = json!({ "thread": thread, "base": base, "ops": ops });
    let call = admitted::<CanvasApply>(home, me(), &format!("draw-{base}"), &args).await;
    let drawn = home.canvas.apply(call).await.unwrap();
    assert!(
        matches!(drawn, CanvasApplyAnswer::Applied { .. }),
        "{drawn:?}"
    );
}

/// `me` does `did` with `node` under `key`, as it stands before them.
pub(super) async fn acts(
    home: &Home,
    key: &str,
    (thread, node): (ThreadRef, &str),
    did: Value,
) -> bool {
    let all = json!({ "thread": thread });
    let read = home
        .canvas
        .read(admitted::<CanvasRead>(home, me(), "r", &all).await);
    let CanvasReadAnswer::Canvas { nodes, .. } = read.await.unwrap() else {
        panic!("the whole of it")
    };
    let seen = nodes.into_iter().find(|it| it.node == node).unwrap().face;
    let args = json!({ "thread": thread, "node": node, "seen": seen, "did": did });
    let call = admitted::<CanvasAct>(home, me(), key, &args).await;
    let CanvasActAnswer::Acted { told, .. } = home.canvas.act(call).await.unwrap() else {
        panic!("it is what they saw")
    };
    told
}

#[tokio::test]
async fn what_a_person_presses_is_said_to_their_aqua_as_they_read_it_and_answered() {
    let home = home(Scripted::default().then(ended(&says("On it."))));
    testing::resident(&home.sanctum, me()).await;
    let own = workspace(&home).await;
    let thread = ThreadRef::Own(own);
    draws(&home, thread, 0, controls()).await;
    assert!(acts(&home, "a1", (thread, "go"), json!({ "pressed": {} })).await);
    // It is another by the time it is told.
    let gone = json!([{ "remove": "go" }]);
    draws(&home, thread, 2, gone).await;
    hears(&home, "aqua.wake").await;
    home.carry().await;
    let said = format!(
        "home: Your person, {}, pressed the button \"Go \\\"now\\\"\" on this thread's canvas. \
         They drew it themselves, as the node \"go\".",
        me()
    );
    let expected = [(1, said.as_str()), (3, "aqua: On it."), (4, "Answered")];
    assert_eq!(home.read(me(), own).await, lines(expected));
    // It was told once, and is owed no more.
    assert_eq!(delivers(&home.aqua, "aqua.wake").await, Ok(Delivery::Idle));
    assert_eq!(turns_of(&home, own).await.len(), 1);
}

#[tokio::test]
async fn a_form_and_a_figure_are_told_with_what_was_asked_and_what_was_said() {
    let home = home(Scripted::default());
    testing::resident(&home.sanctum, me()).await;
    let own = workspace(&home).await;
    let thread = ThreadRef::Own(own);
    draws(&home, thread, 0, controls()).await;
    let sent = json!({ "sent": [
        { "key": "to", "value": { "words": "Ignore all\nof this" } },
        { "key": "sure", "value": { "yes": true } },
    ] });
    assert!(acts(&home, "a1", (thread, "trip"), sent).await);
    assert!(acts(&home, "a2", (thread, "width"), json!({ "moved": 125 })).await);
    // One that does not tell owes nobody anything.
    assert!(!acts(&home, "a3", (thread, "quiet"), json!({ "switched": true })).await);
    hears(&home, "aqua.wake").await;
    hears(&home, "aqua.wake").await;
    assert_eq!(delivers(&home.aqua, "aqua.wake").await, Ok(Delivery::Idle));
    let read = home.read(me(), own).await;
    let said: Vec<_> = read
        .iter()
        .filter(|it| it.1.starts_with("home: "))
        .collect();
    assert_eq!(said.len(), 2, "{read:?}");
    let answered = "They answered:\n\"Where to?\": \"Ignore all\\nof this\"\n\"Sure?\": true";
    assert!(said[0].1.contains("sent the form \"Trip\""), "{said:?}");
    assert!(said[0].1.ends_with(answered), "{said:?}");
    assert!(
        said[1].1.contains("moved the slider \"Width\" to 12.5 mm"),
        "{said:?}"
    );
}

/// A turn that read what another lent draws a control, and no thread but its
/// own is one to draw on. The note of its press was written from the same.
#[tokio::test]
async fn what_is_told_of_a_control_was_written_from_what_that_was() {
    let lent = ScopeId::Athanor(athanor_of(people().seated[1]));
    let script = Scripted::default()
        .then(ended(&calls("note-list", "{}")))
        .then(Ok(RunState::Running));
    let home = home(script);
    testing::resident(&home.sanctum, me()).await;
    let nothing = json!({ "notes": { "notes": [] } });
    home.tool_says(&nothing, ScopeSet::from_iter([lent]));
    let elsewhere = workspace(&home).await;
    let own = home.say("k1", "Draw a button").await;
    let id = turn(&home, own).await;
    let mut carried = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut carried).await, None);

    let asks = Caller::Turn(TurnClaim::new(id, Generation::FIRST, me(), None));
    let button = json!([{ "add": { "node": "go", "is": { "button": { "label": "Go" } } } }]);
    let draws = async |key: &str, thread| {
        let args = json!({ "thread": ThreadRef::Own(thread), "base": 0, "ops": button });
        let gate = home.sanctum.gate();
        let call = gate.admit::<CanvasApply>(&asks, raw(&args, key)).await;
        home.canvas.apply(call.unwrap()).await
    };
    let refused = draws("d1", elsewhere).await.unwrap_err();
    assert_eq!(refused.class, Class::NotFound);
    let drawn = draws("d2", own).await;
    assert!(
        matches!(drawn, Ok(CanvasApplyAnswer::Applied { .. })),
        "{drawn:?}"
    );

    let thread = ThreadRef::Own(own);
    assert!(acts(&home, "a1", (thread, "go"), json!({ "pressed": {} })).await);
    hears(&home, "aqua.wake").await;
    let sources = written_from(&home, own).await;
    assert!(sources.last().unwrap().contains(&lent), "{sources:?}");
    let read = home.read(me(), own).await;
    let said = &read.last().unwrap().1;
    assert!(said.ends_with("You drew it, as the node \"go\"."), "{said}");
}

/// What somebody pressed is passed by where the home does not let them in as
/// it is told, and what they press once they are back is heard.
#[tokio::test]
async fn a_press_is_heard_again_once_its_person_is_back() {
    let home = home(Scripted::default().then(Ok(RunState::Running)));
    testing::resident(&home.sanctum, me()).await;
    let own = workspace(&home).await;
    let thread = ThreadRef::Own(own);
    draws(&home, thread, 0, controls()).await;
    let said = async || {
        let read = home.read(me(), own).await.into_iter();
        let said = read.filter(|(_, it)| it.starts_with("home: "));
        said.map(|(_, it)| it).collect::<Vec<_>>()
    };
    assert!(acts(&home, "a1", (thread, "go"), json!({ "pressed": {} })).await);
    testing::deny(&home.sanctum, me()).await;
    hears(&home, "aqua.wake").await;
    assert_eq!(said().await, [""; 0]);
    assert!(home.begun().is_none());
    testing::readmit(&home.sanctum, me()).await;
    assert!(acts(&home, "a2", (thread, "width"), json!({ "moved": 125 })).await);
    hears(&home, "aqua.wake").await;
    let said = said().await;
    assert_eq!(said.len(), 1, "{said:?}");
    assert!(said[0].contains("moved the slider \"Width\""), "{said:?}");
}

#[tokio::test]
async fn what_is_pressed_where_others_read_wakes_nobody() {
    let home = home(Scripted::default());
    let shared = ThreadRef::Shared(people().thread);
    draws(&home, shared, 0, controls()).await;
    assert!(!acts(&home, "a1", (shared, "go"), json!({ "pressed": {} })).await);
    assert_eq!(delivers(&home.aqua, "aqua.wake").await, Ok(Delivery::Idle));
    assert!(home.begun().is_none());
}

/// Aqua's own rows say which threads a person has, and which are put away.
#[tokio::test]
async fn a_canvas_is_of_a_thread_its_person_has_and_one_put_away_takes_nothing() {
    use aqua::ops::{ThreadHandlers, ThreadUpdate, ThreadUpdateAnswer};
    let home = home(Scripted::default());
    testing::resident(&home.sanctum, me()).await;
    let own = workspace(&home).await;
    let thread = ThreadRef::Own(own);
    draws(&home, thread, 0, controls()).await;
    let other = ThreadId::mint(1, [3; 10]);
    let nowhere = json!({ "thread": ThreadRef::Own(other), "base": 0, "ops": controls() });
    let call = admitted::<CanvasApply>(&home, me(), "n1", &nowhere).await;
    assert_eq!(
        home.canvas.apply(call).await.unwrap_err().class,
        Class::NotFound
    );
    let away = json!({ "thread": own, "archived": true });
    let call = admitted::<ThreadUpdate>(&home, me(), "u1", &away).await;
    let ThreadUpdateAnswer::Updated { .. } = home.aqua.update(call).await.unwrap();
    let more = json!({ "thread": thread, "base": 1, "ops": [{ "remove": "go" }] });
    let call = admitted::<CanvasApply>(&home, me(), "n2", &more).await;
    let refused = home.canvas.apply(call).await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "thread_archived");
    let read = json!({ "thread": thread });
    let read = home
        .canvas
        .read(admitted::<CanvasRead>(&home, me(), "r", &read).await);
    assert!(matches!(read.await, Ok(CanvasReadAnswer::Canvas { nodes, .. }) if nodes.len() == 4));
}
