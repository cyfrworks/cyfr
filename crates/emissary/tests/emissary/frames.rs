// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What an open tincture's frame asks, carried by the kernel that shows it
//! and judged by the frame's own row.

use opus::testkit::Scripted;
use opus::{RunEnd, RunState};
use prima::json;
use prima::{Class, Reason, Refusal};
use sanctum::ops::{SharedThreadHandlers, SharedThreadRemove};
use sanctum::testing::{self, FakeCustody, carol};
use serde_json::{Value, json};

use crate::support::{House, Kernel, THREAD, WEATHER, WITHIN};

const HTTP: &str = "r:local.http:2.0.4";
/// How long nothing has to come for it to be taken that nothing does.
const QUIET: std::time::Duration = std::time::Duration::from_millis(150);

/// A house whose next `runs` runs go on until the test ends them.
fn running(runs: usize) -> House {
    let script = (0..runs).fold(Scripted::default(), |script, _| {
        script.then(Ok(RunState::Running))
    });
    House::with(script, FakeCustody::default(), Vec::new())
}

async fn opens(kernel: &mut Kernel) -> String {
    let opened = kernel
        .calls(90, "frame.open", json!({ "entry": WEATHER }))
        .await;
    opened["ok"]["opened"]["frame"].as_str().unwrap().to_owned()
}

fn invoke(frame: &str, id: u64, reagent: &str) -> Value {
    json!({ "t": "frame", "frame_id": frame, "msg": {
        "t": "invoke", "id": id, "ref": reagent, "fn": "api#fetch",
        "args": { "url": "https://wttr.in/Paris?format=j1" },
    } })
}

/// The message a frame is sent next, and which frame it is for.
async fn told(kernel: &mut Kernel) -> (String, Value) {
    let said = kernel.hears().await;
    assert_eq!(said["t"], "frame", "{said}");
    let frame = said["frame_id"].as_str().unwrap().to_owned();
    (frame, said["msg"].clone())
}

/// Waits until `count` runs were started.
async fn started(house: &House, count: usize) -> Vec<opus::testkit::Started> {
    let started = async {
        loop {
            let started = house.runs.started();
            if started.len() >= count {
                return started;
            }
            tokio::time::sleep(std::time::Duration::from_millis(2)).await;
        }
    };
    let started = tokio::time::timeout(WITHIN, started).await.unwrap();
    assert_eq!(started.len(), count);
    started
}

fn value(value: Value) -> json::Value {
    json::read(value.to_string().as_bytes()).unwrap()
}

#[tokio::test]
async fn a_frame_runs_what_its_release_names_and_hears_what_it_came_to() {
    let house = running(2);
    let cookie = house.alice().await;
    let mut kernel = Kernel::ready(&house, &cookie).await;
    let frame = opens(&mut kernel).await;
    kernel.says(&invoke(&frame, 1, HTTP)).await;
    let [asked] = &started(&house, 1).await[..] else {
        panic!("one run")
    };
    // As the tincture asked: the version, the function and its arguments.
    assert_eq!(asked.entry.to_string(), HTTP);
    assert_eq!(asked.function, "api#fetch");
    let url = asked.input.get("url").and_then(json::Value::as_text);
    assert_eq!(url, Some("https://wttr.in/Paris?format=j1"));
    kernel.hears_nothing().await;

    let returned = json!({ "ok": { "status": 200, "body": "e30=" } });
    let end = RunEnd::Completed(value(returned.clone()));
    house.ends(asked.run, end).await;
    let result = json!({ "t": "result", "id": 1, "ok": returned });
    assert_eq!(told(&mut kernel).await, (frame.clone(), result));

    // Why there is nothing is said as every refusal is.
    kernel.says(&invoke(&frame, 2, HTTP)).await;
    let run = started(&house, 2).await[1].run;
    let why = Refusal::new(Class::Unavailable, Reason::new("run_failed"), "No.");
    house.ends(run, RunEnd::Failed(why)).await;
    let (_, result) = told(&mut kernel).await;
    assert_eq!(
        result,
        json!({ "t": "result", "id": 2, "refusal": {
            "class": "unavailable", "reason": "run_failed", "message": "No.",
            "stage": "handler",
        } })
    );
}

#[tokio::test]
async fn a_frame_asks_for_nothing_its_release_does_not_name() {
    let house = running(9);
    let cookie = house.alice().await;
    let mut kernel = Kernel::ready(&house, &cookie).await;
    let frame = opens(&mut kernel).await;
    for (reagent, reason) in [
        ("r:local.openai:2.0.3", "undeclared"),
        ("r:local.http:2.0.5", "undeclared"),
        (WEATHER, "undeclared"),
        ("http", "arguments_malformed"),
    ] {
        kernel.says(&invoke(&frame, 7, reagent)).await;
        let (_, msg) = told(&mut kernel).await;
        assert_eq!((&msg["t"], &msg["id"]), (&json!("result"), &json!(7)));
        assert_eq!(msg["refusal"]["reason"], reason, "{reagent}");
        assert_eq!(msg.get("ok"), None);
    }
    // The session alone would let its person run it.
    let run = json!({ "entry": "r:local.http", "function": "api#read", "input": {} });
    assert!(kernel.calls(8, "run.start", run).await["ok"].is_object());
    assert_eq!(house.runs.started().len(), 1);
}

#[tokio::test]
async fn a_frame_is_its_own_sessions_and_nobody_elses() {
    let house = running(9);
    let cookie = house.alice().await;
    let mut kernel = Kernel::ready(&house, &cookie).await;
    let frame = opens(&mut kernel).await;
    // The same person, signed in elsewhere.
    let elsewhere = house.alice().await;
    let mut other = Kernel::ready(&house, &elsewhere).await;
    let never = "frm_01a09fee-045b-770b-b745-a62792bb8798";
    for (kernel, frame) in [(&mut other, &*frame), (&mut kernel, never)] {
        kernel.says(&invoke(frame, 1, HTTP)).await;
        let (_, msg) = told(kernel).await;
        assert_eq!(msg["refusal"]["reason"], "frame_not_found");
    }
    // Another session's kernel does not close it either.
    let close = json!({ "t": "frame", "frame_id": frame, "msg": { "t": "close" } });
    other.says(&close).await;
    other.hears_nothing().await;
    kernel.says(&invoke(&frame, 2, HTTP)).await;
    started(&house, 1).await;
}

#[tokio::test]
async fn a_frame_that_is_closed_asks_no_more_and_waits_for_nothing() {
    let house = running(2);
    let cookie = house.alice().await;
    let mut kernel = Kernel::ready(&house, &cookie).await;
    let frame = opens(&mut kernel).await;
    kernel.says(&invoke(&frame, 1, HTTP)).await;
    started(&house, 1).await;
    let close = json!({ "t": "frame", "frame_id": frame, "msg": { "t": "close" } });
    kernel.says(&close).await;
    let (_, msg) = told(&mut kernel).await;
    assert_eq!(
        (&msg["id"], &msg["refusal"]["reason"]),
        (&json!(1), &json!("frame_not_found"))
    );
    kernel.says(&invoke(&frame, 2, HTTP)).await;
    let (_, msg) = told(&mut kernel).await;
    assert_eq!(
        (&msg["id"], &msg["refusal"]["reason"]),
        (&json!(2), &json!("frame_not_found"))
    );
    started(&house, 1).await;
}

#[tokio::test]
async fn a_frame_closed_over_one_socket_is_waited_for_over_none() {
    let house = running(1);
    let cookie = house.alice().await;
    let mut kernel = Kernel::ready(&house, &cookie).await;
    let mut other = Kernel::ready(&house, &cookie).await;
    let frame = opens(&mut kernel).await;
    kernel.says(&invoke(&frame, 1, HTTP)).await;
    started(&house, 1).await;
    kernel.hears_nothing().await;

    // The run goes on, and says nothing.
    let close = json!({ "t": "frame", "frame_id": frame, "msg": { "t": "close" } });
    other.says(&close).await;
    // Its own kernel is told that it is closed, and what it waited for that
    // it is over.
    let over = is_over(&mut kernel, &frame, 1).await;
    assert_eq!(over["refusal"]["reason"], "frame_not_found");
    kernel.hears_nothing().await;
    other.hears_nothing().await;
}

#[tokio::test]
async fn a_frame_outlasts_the_socket_it_was_opened_over() {
    let house = running(2);
    let cookie = house.alice().await;
    let mut kernel = Kernel::ready(&house, &cookie).await;
    let frame = opens(&mut kernel).await;
    kernel.says(&invoke(&frame, 1, HTTP)).await;
    started(&house, 1).await;
    // What it asked is lost with the socket, as its kernel says it is.
    drop(kernel);
    let mut kernel = Kernel::ready(&house, &cookie).await;
    kernel.says(&invoke(&frame, 2, HTTP)).await;
    let runs = started(&house, 2).await;
    for run in &runs {
        let end = RunEnd::Completed(value(json!(run.run)));
        house.ends(run.run, end).await;
    }
    let (_, msg) = told(&mut kernel).await;
    let result = json!({ "t": "result", "id": 2, "ok": runs[1].run });
    assert_eq!(msg, result);
    kernel.hears_nothing().await;
}

#[tokio::test]
async fn a_frame_asks_for_so_much_at_once_and_no_more() {
    let house = running(40);
    let cookie = house.alice().await;
    let mut kernel = Kernel::ready(&house, &cookie).await;
    let frame = opens(&mut kernel).await;
    // One frame waits for so much, and is told so past that.
    for id in 0..9 {
        kernel.says(&invoke(&frame, id, HTTP)).await;
    }
    let (of, msg) = told(&mut kernel).await;
    assert_eq!(of, frame);
    assert_eq!(
        (&msg["id"], &msg["refusal"]["class"]),
        (&json!(8), &json!("rate_limited"))
    );
    started(&house, 8).await;
    // What it waits for keeps no other frame from asking, up to what the
    // socket waits for in all.
    let other = opens(&mut kernel).await;
    for id in 0..9 {
        kernel.says(&invoke(&other, id, HTTP)).await;
    }
    let (of, msg) = told(&mut kernel).await;
    assert_eq!(of, other);
    assert_eq!(
        (&msg["id"], &msg["refusal"]["class"]),
        (&json!(8), &json!("rate_limited"))
    );
    started(&house, 16).await;
    let third = opens(&mut kernel).await;
    kernel.says(&invoke(&third, 0, HTTP)).await;
    let (of, msg) = told(&mut kernel).await;
    assert_eq!(
        (of, &msg["refusal"]["class"]),
        (third, &json!("rate_limited"))
    );
    // A place is free again once what held it is answered.
    let run = started(&house, 16).await[0].run;
    house.ends(run, RunEnd::Completed(value(json!({})))).await;
    let (of, msg) = told(&mut kernel).await;
    assert_eq!((of, &msg["id"]), (frame.clone(), &json!(0)));
    kernel.says(&invoke(&frame, 9, HTTP)).await;
    started(&house, 17).await;
}

fn tells(frame: &str, value: &Value) -> Value {
    json!({ "t": "frame", "frame_id": frame, "msg": { "t": "tell", "value": value } })
}

#[tokio::test]
async fn what_a_frame_tells_is_heard_by_the_others_open_on_the_same_and_by_no_other() {
    let house = running(1);
    let cookie = house.alice().await;
    let mut one = Kernel::ready(&house, &cookie).await;
    let mut two = Kernel::ready(&house, &cookie).await;
    let first = opens(&mut one).await;
    let second = opens(&mut two).await;
    // Another person's, open on the same tincture and on data of their own.
    let theirs = house.joins(&cookie, &carol()).await;
    let mut other = Kernel::ready(&house, &theirs).await;
    let third = opens(&mut other).await;

    // It is told to every kernel of the session that shows the other frame,
    // as it was said, and to the frame that said it not at all.
    let cursor = json!({ "cursor": [1, 2.50] });
    one.says(&tells(&first, &cursor)).await;
    let mut before = 0;
    for kernel in [&mut one, &mut two] {
        let (to, msg) = told(kernel).await;
        assert_eq!(to, second);
        assert_eq!((&msg["t"], &msg["value"]), (&json!("told"), &cursor));
        // Whose frame it was, and when.
        assert_eq!(msg["from"], json!(house.person(&cookie).await));
        let at = msg["at"].as_str().unwrap();
        assert!(at.ends_with('Z') && at.contains('T'), "{at}");
        let revision = msg["revision"].as_u64().unwrap();
        // The next that is told is told after it.
        assert!(revision > std::mem::replace(&mut before, revision - 1));
    }
    // What another person's frame tells stays with what is theirs.
    other.says(&tells(&third, &cursor)).await;
    // A kernel tells nothing for a frame of another session.
    other.says(&tells(&first, &cursor)).await;
    // A tell that waits for an answer is none.
    let numbered = json!({ "t": "frame", "frame_id": first, "msg": {
        "t": "tell", "id": 1, "value": 1,
    } });
    one.says(&numbered).await;
    for kernel in [&mut one, &mut two, &mut other] {
        kernel.hears_nothing().await;
    }

    // A frame that was closed hears nothing more. What it still waited for
    // ends first, and says that it is closed.
    two.says(&invoke(&second, 1, HTTP)).await;
    started(&house, 1).await;
    let close = json!({ "t": "frame", "frame_id": second, "msg": { "t": "close" } });
    two.says(&close).await;
    let (_, msg) = told(&mut two).await;
    assert_eq!(msg["refusal"]["reason"], "frame_not_found");
    one.says(&tells(&first, &cursor)).await;
    for kernel in [&mut one, &mut two, &mut other] {
        kernel.hears_nothing().await;
    }
}

#[tokio::test]
async fn what_a_frame_asks_its_person_for_is_refused_where_it_may_not_be_asked() {
    let house = running(0);
    let cookie = house.alice().await;
    let mut kernel = Kernel::ready(&house, &cookie).await;
    let frame = opens(&mut kernel).await;
    let asks = |frame: &str, id: u64, operation: &str| {
        json!({ "t": "frame", "frame_id": frame, "msg": {
            "t": "request", "id": id, "operation": operation, "args": {},
        } })
    };
    let cases = [
        // No name of an operation, and one of none.
        ("no name", "not_found", "not_offered_here"),
        ("message.gone", "forbidden", "not_a_frames_to_ask"),
        // One no frame asks for, whoever its person is.
        ("message.send", "forbidden", "not_a_frames_to_ask"),
        ("frame.open", "forbidden", "not_a_frames_to_ask"),
    ];
    for (id, (operation, class, reason)) in (1..).zip(cases) {
        kernel.says(&asks(&frame, id, operation)).await;
        let (to, msg) = told(&mut kernel).await;
        assert_eq!(
            (to, &msg["t"], &msg["id"]),
            (frame.clone(), &json!("result"), &json!(id))
        );
        let why = &msg["refusal"];
        assert_eq!(
            (&why["class"], &why["reason"]),
            (&json!(class), &json!(reason)),
            "{msg}"
        );
        assert_eq!(msg.get("ok"), None);
    }
    // A frame of another session asks for nothing here.
    let elsewhere = house.alice().await;
    let mut other = Kernel::ready(&house, &elsewhere).await;
    other.says(&asks(&frame, 9, "message.send")).await;
    let (_, msg) = told(&mut other).await;
    assert_eq!(msg["refusal"]["reason"], "frame_not_found");
    // Nobody was asked anything: no card was raised for any of it.
    let cards = json!({ "t": "sub", "id": 1, "stream": "system.cards", "args": {} });
    kernel.says(&cards).await;
    kernel.hears_nothing().await;
}

#[tokio::test]
async fn a_frame_tells_only_so_much_and_so_often_and_keeps_nobody_waiting() {
    let house = running(0);
    let cookie = house.alice().await;
    let mut one = Kernel::ready(&house, &cookie).await;
    let mut two = Kernel::ready(&house, &cookie).await;
    let first = opens(&mut one).await;
    let second = opens(&mut two).await;
    // Whether what the first frame told reached the other, at every kernel
    // of its session.
    async fn reaches(kernels: [&mut Kernel; 2], frames: [&str; 2], value: &Value) -> bool {
        let [one, two] = kernels;
        one.says(&tells(frames[0], value)).await;
        match tokio::time::timeout(QUIET, one.hears()).await {
            Ok(said) => {
                assert_eq!(said["frame_id"], *frames[1]);
                assert_eq!(told(two).await.1["value"], *value);
                true
            }
            Err(_) => false,
        }
    }
    let frames = [&*first, &*second];

    // As much as a tell holds is passed on, and a byte more is not.
    let most = "x".repeat(3_072 - 2);
    assert!(reaches([&mut one, &mut two], frames, &json!(most)).await);
    let more = json!(format!("{most}x"));
    assert!(!reaches([&mut one, &mut two], frames, &more).await);
    // So often in one second of the home's clock, and no more.
    for _ in 1..20 {
        assert!(reaches([&mut one, &mut two], frames, &json!(1)).await);
    }
    assert!(!reaches([&mut one, &mut two], frames, &json!(1)).await);
    // However much more it tells, whoever else asks is answered.
    for _ in 0..500 {
        one.says(&tells(&first, &json!(most))).await;
    }
    let stopped = two.calls(7, "thread.stop", json!({ "thread": THREAD }));
    assert_eq!(stopped.await["ok"], json!({ "idle": {} }));
    let stopped = one.calls(8, "thread.stop", json!({ "thread": THREAD }));
    assert_eq!(stopped.await["ok"], json!({ "idle": {} }));
    two.hears_nothing().await;
    // In the next second it tells again.
    house.clock.advance_ms(1_000);
    assert!(reaches([&mut one, &mut two], frames, &json!(2)).await);
}

fn message(frame: &str, msg: &Value) -> Value {
    json!({ "t": "frame", "frame_id": frame, "msg": msg })
}

/// Has a frame ask `msg`, and answers what it is told next.
async fn asks(kernel: &mut Kernel, frame: &str, msg: Value) -> Value {
    kernel.says(&message(frame, &msg)).await;
    let (to, said) = told(kernel).await;
    assert_eq!(to, frame);
    said
}

fn sub(id: u64, stream: &str) -> Value {
    json!({ "t": "sub", "id": id, "stream": stream, "subject": null })
}

fn put(id: u64, key: &str, value: &Value, base: u64) -> Value {
    json!({ "t": "put", "id": id, "key": key, "value": value, "base": base, "send": false })
}

/// The event of the message `id` a frame is told next, without the times.
async fn event(kernel: &mut Kernel, id: u64) -> Value {
    let (_, mut msg) = told(kernel).await;
    assert_eq!(
        (&msg["t"], &msg["id"]),
        (&json!("event"), &json!(id)),
        "{msg}"
    );
    for times in ["/event", "/event/data"] {
        let of = msg.pointer_mut(times).and_then(Value::as_object_mut);
        if let Some(at) = of.and_then(|of| of.remove("at")) {
            assert!(at.as_str().unwrap().ends_with('Z'), "{at}");
        }
    }
    msg["event"].take()
}

fn kept(kind: &str, key: &str, value: &Value, revision: u64) -> Value {
    json!({ "type": "event", "stream": "frame.state", "subject": null, "id": null, "data": {
        "kind": kind, "key": key, "value": value, "revision": revision,
    } })
}

#[tokio::test]
async fn what_a_page_keeps_is_heard_by_every_frame_on_it_first_whole_and_then_as_it_changes() {
    let house = running(0);
    let cookie = house.alice().await;
    let mut one = Kernel::ready(&house, &cookie).await;
    let mut two = Kernel::ready(&house, &cookie).await;
    let (first, second) = (opens(&mut one).await, opens(&mut two).await);

    // Nothing is there yet, and that is said.
    one.says(&message(&first, &sub(1, "frame.state"))).await;
    assert_eq!(event(&mut one, 1).await, json!({ "type": "subscribed" }));
    let picture = |revision: u64| json!({ "type": "snapshot", "revision": revision });
    assert_eq!(event(&mut one, 1).await, picture(0));

    let trip = json!({ "title": "Lisbon", "days": 4 });
    let saved = asks(&mut two, &second, put(1, "draft", &trip, 0)).await;
    let revision = |revision: u64| json!({ "saved": { "revision": revision } });
    assert_eq!(saved, json!({ "t": "result", "id": 1, "ok": revision(1) }));
    assert_eq!(event(&mut one, 1).await, kept("set", "draft", &trip, 1));

    // Whoever read an older one is told what stands, and keeps nothing.
    let stale = asks(&mut one, &first, put(2, "draft", &json!(1), 0)).await;
    let stands = json!({ "refused": { "reason": "stale", "revision": 1, "value": trip } });
    assert_eq!(stale["ok"], stands);
    let refused = asks(&mut one, &first, put(3, "a key", &json!(1), 0)).await;
    assert_eq!(refused["refusal"]["class"], "invalid_argument");

    let more = asks(&mut two, &second, put(2, "pinned", &json!(true), 0)).await;
    assert_eq!(more["ok"], revision(2));
    assert_eq!(
        event(&mut one, 1).await,
        kept("set", "pinned", &json!(true), 2)
    );
    let gone = asks(&mut two, &second, put(3, "draft", &Value::Null, 1)).await;
    assert_eq!(gone["ok"], revision(3));
    assert_eq!(
        event(&mut one, 1).await,
        kept("removed", "draft", &Value::Null, 3)
    );

    // One that is read no more is said no more of, and one that begins to
    // read hears what there is by then.
    one.says(&message(&first, &json!({ "t": "unsub", "id": 1 })))
        .await;
    asks(&mut two, &second, put(4, "city", &json!("Porto"), 0)).await;
    one.hears_nothing().await;
    one.says(&message(&first, &sub(4, "frame.state"))).await;
    assert_eq!(event(&mut one, 4).await, json!({ "type": "subscribed" }));
    for (key, value, at) in [("pinned", json!(true), 2), ("city", json!("Porto"), 4)] {
        let mut there = kept("set", key, &value, at);
        there["data"]["refresh"] = json!(true);
        assert_eq!(event(&mut one, 4).await, there);
    }
    assert_eq!(event(&mut one, 4).await, picture(4));

    // A frame of another session keeps nothing here and reads nothing.
    let elsewhere = house.alice().await;
    let mut other = Kernel::ready(&house, &elsewhere).await;
    for msg in [sub(1, "frame.state"), put(2, "city", &json!(1), 4)] {
        let said = asks(&mut other, &first, msg).await;
        assert_eq!(said["refusal"]["reason"], "frame_not_found");
    }
}

#[tokio::test]
async fn whatever_a_page_may_not_have_is_refused_and_never_left_unanswered() {
    let house = running(0);
    let cookie = house.alice().await;
    let mut kernel = Kernel::ready(&house, &cookie).await;
    let weather = opens(&mut kernel).await;
    let canvas = json!({ "entry": "t:local.canvas" });
    let canvas = kernel.calls(91, "frame.open", canvas).await;
    let canvas = canvas["ok"]["opened"]["frame"].as_str().unwrap().to_owned();
    let card = "19";
    let link = "https://example.com/";
    let mut id = 0;
    for (frame, msg, class, reason) in [
        // What its release does not say it reads.
        (&weather, sub(0, "cards.changes"), "forbidden", "undeclared"),
        (
            &canvas,
            sub(0, "attention.changes"),
            "forbidden",
            "undeclared",
        ),
        (&weather, sub(0, "system.cards"), "forbidden", "undeclared"),
        // What it says, and it draws no thread.
        (
            &canvas,
            sub(0, "cards.changes"),
            "forbidden",
            "frame_without_thread",
        ),
        (
            &canvas,
            json!({ "t": "sub", "stream": "runs.changes", "subject": "someone's" }),
            "not_found",
            "stream_not_offered",
        ),
        (
            &weather,
            json!({ "t": "sub", "stream": "frame.state", "subject": "someone's" }),
            "not_found",
            "stream_not_offered",
        ),
        (
            &weather,
            json!({ "t": "card", "acts": [{ "card": card, "act": "dismiss" }] }),
            "forbidden",
            "act_undeclared",
        ),
        (
            &canvas,
            json!({ "t": "card", "acts": [{ "card": card, "act": "dismiss" }] }),
            "forbidden",
            "frame_without_thread",
        ),
        (
            &canvas,
            json!({ "t": "open_link", "card": card, "revision": 1, "url": link }),
            "forbidden",
            "frame_without_thread",
        ),
        // Nobody's Aqua hears a page that is of no thread of theirs.
        (
            &canvas,
            json!({ "t": "put", "key": "a", "value": 1, "base": 0, "send": true }),
            "invalid_argument",
            "no_aqua_here",
        ),
    ] {
        id += 1;
        let mut msg = msg;
        msg["id"] = json!(id);
        let said = asks(&mut kernel, frame, msg.clone()).await;
        assert_eq!((&said["t"], &said["id"]), (&json!("result"), &json!(id)));
        let why = &said["refusal"];
        let met = (why["class"].as_str(), why["reason"].as_str());
        assert_eq!(met, (Some(class), Some(reason)), "{msg}");
    }

    // A frame reads only so many at once, and one it let go makes room.
    for nth in 100..108 {
        kernel
            .says(&message(&weather, &sub(nth, "frame.state")))
            .await;
        event(&mut kernel, nth).await;
        event(&mut kernel, nth).await;
    }
    let said = asks(&mut kernel, &weather, sub(108, "frame.state")).await;
    assert_eq!(said["refusal"]["class"], "rate_limited");
    let gone = json!({ "t": "unsub", "id": 100 });
    kernel.says(&message(&weather, &gone)).await;
    kernel
        .says(&message(&weather, &sub(109, "frame.state")))
        .await;
    assert_eq!(
        event(&mut kernel, 109).await,
        json!({ "type": "subscribed" })
    );
}

#[tokio::test]
async fn how_a_person_likes_a_canvas_is_kept_by_its_frame_and_told_the_next() {
    let house = running(0);
    let cookie = house.alice().await;
    let mut kernel = Kernel::ready(&house, &cookie).await;
    let opened = async |kernel: &mut Kernel, id| {
        let args = json!({ "entry": "t:local.canvas" });
        let opened = kernel.calls(id, "frame.open", args).await;
        opened["ok"]["opened"].clone()
    };
    let first = opened(&mut kernel, 91).await;
    let none = json!({ "document": { "widgets": {}, "canvas": {} }, "revision": 0 });
    assert_eq!(first["canvas"]["prefs"], none);
    let frame = first["frame"].as_str().unwrap();

    let prefs = |id: u64, document: Value, base: u64| json!({ "t": "prefs", "id": id, "document": document, "base": base });
    let hides = json!({ "widgets": { "runs": { "on": false } } });
    let now = json!({
        "document": { "widgets": { "runs": { "on": false } }, "canvas": {} }, "revision": 1,
    });
    let said = asks(&mut kernel, frame, prefs(1, hides.clone(), 0)).await;
    assert_eq!(said["ok"], json!({ "saved": now }));
    let later = json!({ "widgets": { "schedules": { "on": true } } });
    let said = asks(&mut kernel, frame, prefs(2, later, 0)).await;
    assert_eq!(said["ok"], json!({ "stale": now }));
    let wild = json!({ "widgets": { "clock": {} } });
    let said = asks(&mut kernel, frame, prefs(3, wild, 1)).await;
    assert_eq!(said["refusal"]["reason"], "preferences_undeclared");
    assert_eq!(opened(&mut kernel, 92).await["canvas"]["prefs"], now);

    let weather = opens(&mut kernel).await;
    let said = asks(&mut kernel, &weather, prefs(1, hides, 0)).await;
    assert_eq!(said["refusal"]["reason"], "no_preferences");
}

/// Opens the canvas over `kernel` on `thread`, or on nothing.
async fn draws(kernel: &mut Kernel, thread: Option<&str>) -> String {
    let mut args = json!({ "entry": "t:local.canvas" });
    if let Some(thread) = thread {
        args["thread"] = json!(thread);
    }
    let opened = kernel.calls(93, "frame.open", args).await;
    let frame = &opened["ok"]["opened"]["frame"];
    frame
        .as_str()
        .unwrap_or_else(|| panic!("{opened}"))
        .to_owned()
}

/// A shared thread `cookies` sit in, which the canvas of the first draws.
async fn shares(house: &House, cookies: &[&str]) -> (prima::SharedThreadId, String) {
    let thread = prima::SharedThreadId::mint(1, [7; 10]);
    let mut seated = Vec::new();
    for cookie in cookies {
        seated.push(house.person(cookie).await);
    }
    testing::sits(&house.sanctum, thread, &seated).await;
    let mut kernel = Kernel::ready(house, cookies[0]).await;
    let page = json!({ "thread": thread, "canvas": "t:local.canvas", "at": 0 });
    let set = kernel.calls(94, "frame.page", page).await;
    assert_eq!(set["ok"], json!({ "written": { "revision": 1 } }), "{set}");
    (thread, thread.to_string())
}

/// What a canvas reads and does is of the thread its own row names, asked as
/// its person, and told as the SDK reads it.
#[tokio::test]
async fn a_canvas_reads_and_works_with_the_cards_of_the_thread_it_draws() {
    let house = running(0);
    let cookie = house.alice().await;
    let mut kernel = Kernel::ready(&house, &cookie).await;
    let frame = draws(&mut kernel, Some(THREAD)).await;
    let card = json!({ "id": "tcd_1", "kind": "card", "revision": 4, "params": { "n": 1.50 } });
    let item = |refresh: bool| json!({ "item": { "refresh": refresh, "data": card } });
    house.cards.tells([
        item(true),
        json!({ "snapshot": { "at": 1_000, "revision": 9 } }),
        item(false),
        json!({ "resync": {} }),
    ]);
    kernel
        .says(&message(&frame, &sub(1, "cards.changes")))
        .await;
    let read = ("cards.changes".to_owned(), json!({ "thread": THREAD }));
    let told = |refresh: bool| {
        let mut data = card.clone();
        if refresh {
            data["refresh"] = json!(true);
        }
        json!({ "type": "event", "stream": "cards.changes", "subject": null, "id": null, "data": data })
    };
    for expected in [
        json!({ "type": "subscribed" }),
        told(true),
        json!({ "type": "snapshot", "revision": 9 }),
        told(false),
        json!({ "type": "resync" }),
    ] {
        assert_eq!(event(&mut kernel, 1).await, expected);
    }
    assert_eq!(house.cards.asked(), [read]);

    // All of its acts go in one call, of the thread no message names.
    let acts = json!({ "t": "card", "id": 2, "acts": [
        { "card": "tcd_1", "act": "answer", "question": "0a", "picked": [1] },
        { "card": "tcd_2", "act": "change", "set": { "text": "" }, "base": 4 },
        { "card": "tcd_3", "act": "dismiss" },
    ] });
    house.cards.answers(json!({ "acted": { "cards": [] } }));
    let said = asks(&mut kernel, &frame, acts.clone()).await;
    assert_eq!(said["ok"], json!({ "accepted": {} }), "{said}");
    let call = json!({ "thread": THREAD, "frame": frame, "acts": [
        { "answer": { "card": "tcd_1", "question": "0a", "picked": [1] } },
        { "change": { "card": "tcd_2", "set": { "text": "" }, "base": 4 } },
        { "dismiss": { "card": "tcd_3" } },
    ] });
    assert_eq!(house.cards.asked(), [("card.act".to_owned(), call)]);
    // One act its release does not declare, and none is asked for.
    for set in [json!({ "params": 1 }), json!({ "text": "", "params": 1 })] {
        let mixed = json!({ "t": "card", "id": 2, "acts": [
            { "card": "tcd_3", "act": "dismiss" },
            { "card": "tcd_2", "act": "change", "set": set, "base": 4 },
        ] });
        let refused = asks(&mut kernel, &frame, mixed).await;
        assert_eq!(refused["refusal"]["reason"], "act_undeclared", "{refused}");
    }
    assert!(house.cards.asked().is_empty());
    let stale = json!({ "refused": { "reason": "stale", "at": 1, "revision": 5 } });
    house.cards.answers(stale.clone());
    assert_eq!(asks(&mut kernel, &frame, acts).await["ok"], stale);
    house.cards.asked();

    let link = json!({ "t": "open_link", "id": 3, "card": "tcd_1", "revision": 4,
        "url": "https://a.example/" });
    house.cards.answers(json!({ "found": {} }));
    assert_eq!(
        asks(&mut kernel, &frame, link).await["ok"],
        json!({ "found": {} })
    );
    let call =
        json!({ "thread": THREAD, "card": "tcd_1", "revision": 4, "url": "https://a.example/" });
    assert_eq!(house.cards.asked(), [("card.open_link".to_owned(), call)]);
    // And it may say what it keeps to its person's Aqua.
    let sent = json!({ "t": "put", "id": 4, "key": "a", "value": 1, "base": 0, "send": true });
    let saved = asks(&mut kernel, &frame, sent).await;
    assert_eq!(saved["ok"], json!({ "saved": { "revision": 1 } }));
}

const PERSONAL: [&str; 3] = ["runs.changes", "schedules.changes", "schedule_runs.changes"];

#[tokio::test]
async fn a_canvas_of_ones_own_reads_ones_runs_as_they_go() {
    let house = running(0);
    let cookie = house.alice().await;
    let mut kernel = Kernel::ready(&house, &cookie).await;
    let frame = draws(&mut kernel, Some(THREAD)).await;
    for (id, stream) in (1..).zip(PERSONAL) {
        kernel.says(&message(&frame, &sub(id, stream))).await;
        assert_eq!(
            event(&mut kernel, id).await,
            json!({ "type": "subscribed" })
        );
        assert_eq!(event(&mut kernel, id).await["type"], "snapshot");
    }
    // Looked at again, it is what it was.
    house.signals(opus::RUN_STARTED).await;
    kernel.hears_nothing().await;
}

/// A shared thread's canvas is looked at by several people: whatever its
/// release declares, none of what is one of theirs alone is read there, and
/// it speaks to no Aqua.
#[tokio::test]
async fn a_shared_canvas_reads_nothing_of_ones_own_and_says_nothing_to_ones_aqua() {
    let house = running(0);
    let cookie = house.alice().await;
    let (_, thread) = shares(&house, &[&cookie]).await;
    let mut kernel = Kernel::ready(&house, &cookie).await;
    let frame = draws(&mut kernel, Some(&thread)).await;
    for (id, stream) in (1..).zip(PERSONAL) {
        let said = asks(&mut kernel, &frame, sub(id, stream)).await;
        let why = &said["refusal"];
        assert_eq!(
            (&said["t"], &why["class"]),
            (&json!("result"), &json!("forbidden")),
            "{stream}"
        );
        assert_eq!(why["reason"], "personal_stream", "{stream}");
    }
    let send = |send: bool| json!({ "t": "put", "id": 5, "key": "a", "value": 1, "base": 0, "send": send });
    let refused = asks(&mut kernel, &frame, send(true)).await;
    assert_eq!(refused["refusal"]["reason"], "no_aqua_here");
    let kept = asks(&mut kernel, &frame, send(false)).await;
    assert_eq!(kept["ok"], json!({ "saved": { "revision": 1 } }));
    // Its cards are the thread's own, and it reads those.
    kernel
        .says(&message(&frame, &sub(6, "cards.changes")))
        .await;
    assert_eq!(event(&mut kernel, 6).await, json!({ "type": "subscribed" }));
    let read = ("cards.changes".to_owned(), json!({ "thread": thread }));
    assert_eq!(house.cards.asked(), [read]);
}

/// What one says beside the others in a shared thread is heard there by every
/// other who has its canvas open, by nobody who does not, and not by whoever
/// sits there no more.
#[tokio::test]
async fn what_is_told_in_a_shared_thread_stays_with_whoever_sits_there() {
    let house = running(0);
    let alices = house.alice().await;
    let carols = house.joins(&alices, &carol()).await;
    let (id, thread) = shares(&house, &[&alices, &carols]).await;
    let mut alice = Kernel::ready(&house, &alices).await;
    let mut carol = Kernel::ready(&house, &carols).await;
    let hers = draws(&mut alice, Some(&thread)).await;
    let theirs = draws(&mut carol, Some(&thread)).await;
    // The same canvas, open on a thread of one's own and on nothing.
    for thread in [Some(THREAD), None] {
        draws(&mut alice, thread).await;
        draws(&mut carol, thread).await;
    }
    let cursor = json!({ "cursor": [3, 4] });
    alice.says(&tells(&hers, &cursor)).await;
    let (to, msg) = told(&mut carol).await;
    assert_eq!((&to, &msg["value"]), (&theirs, &cursor));
    assert_eq!(msg["from"], json!(house.person(&alices).await));
    alice.hears_nothing().await;
    carol.hears_nothing().await;

    // What it reads there is over with the seat, and it hears no more.
    carol
        .says(&message(&theirs, &sub(1, "cards.changes")))
        .await;
    assert_eq!(event(&mut carol, 1).await, json!({ "type": "subscribed" }));
    let leaves = json!({ "thread": id, "person": house.person(&carols).await });
    let (gate, caller) = (house.sanctum.gate(), house.caller(&carols).await);
    let leaves = sanctum::RawCall::of(&leaves).unwrap();
    let left = gate.admit::<SharedThreadRemove>(&caller, leaves).await;
    SharedThreadHandlers::remove(&*house.sanctum, left.unwrap())
        .await
        .unwrap();
    let over = is_over(&mut carol, &theirs, 1).await;
    assert_eq!(over["refusal"]["class"], "not_found", "{over}");
    alice.says(&tells(&hers, &cursor)).await;
    carol.says(&tells(&theirs, &cursor)).await;
    for kernel in [&mut alice, &mut carol] {
        kernel.hears_nothing().await;
    }
}

/// What the message `id` of `frame` came to, where the frame ended by itself:
/// its kernel is told of both, whichever it hears first.
async fn is_over(kernel: &mut Kernel, frame: &str, id: u64) -> Value {
    let closed = json!({ "t": "closed" });
    let mut said = Vec::new();
    for _ in 0..2 {
        let (to, msg) = told(kernel).await;
        assert_eq!(to, frame);
        said.push(msg);
    }
    assert!(said.contains(&closed), "{said:?}");
    said.retain(|msg| *msg != closed);
    let over = said.pop().expect("it says why it is over");
    assert_eq!((&over["t"], &over["id"]), (&json!("result"), &json!(id)));
    over
}

/// Ends `frame`, as whatever took its right away does.
async fn ends(house: &House, cookie: &str, frame: &str) {
    let session = house.session(cookie).await;
    let (sanctum, frame) = (house.sanctum.clone(), prima::FrameId::parse(frame).unwrap());
    let ended = house.sanctum.store().write(arca::Lane::Normal, move |tx| {
        sanctum.frames().revoke(tx, &session, frame)
    });
    ended.await.unwrap();
}

#[tokio::test]
async fn a_kernel_is_told_of_its_frame_that_ended_by_itself_and_no_other_is() {
    let house = running(0);
    let cookie = house.alice().await;
    let mut one = Kernel::ready(&house, &cookie).await;
    let mut two = Kernel::ready(&house, &cookie).await;
    let (first, stays) = (opens(&mut one).await, opens(&mut one).await);
    let second = opens(&mut two).await;
    ends(&house, &cookie, &first).await;
    let closed = json!({ "t": "closed" });
    assert_eq!(told(&mut one).await, (first.clone(), closed.clone()));
    // Once, and nothing of the frames that go on.
    ends(&house, &cookie, &second).await;
    assert_eq!(told(&mut two).await, (second, closed.clone()));
    one.hears_nothing().await;

    // A frame outlasts its socket: it is of the one it speaks over by then.
    drop(one);
    let mut again = Kernel::ready(&house, &cookie).await;
    again.says(&message(&stays, &sub(7, "frame.state"))).await;
    event(&mut again, 7).await;
    event(&mut again, 7).await;
    ends(&house, &cookie, &stays).await;
    // What it read is over, and says why.
    let over = is_over(&mut again, &stays, 7).await;
    assert_eq!(over["refusal"]["reason"], "frame_not_found");
    again.hears_nothing().await;
}
