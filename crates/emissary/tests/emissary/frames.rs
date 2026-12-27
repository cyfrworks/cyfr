// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What an open tincture's frame asks, carried by the kernel that shows it
//! and judged by the frame's own row.

use opus::testkit::Scripted;
use opus::{RunEnd, RunState};
use prima::json;
use prima::{Class, Reason, Refusal};
use sanctum::testing::{FakeCustody, carol};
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
    let (of, msg) = told(&mut kernel).await;
    assert_eq!((of, &msg["id"]), (frame, &json!(1)));
    assert_eq!(msg["refusal"]["reason"], "frame_not_found");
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
    for kernel in [&mut one, &mut two] {
        let (to, msg) = told(kernel).await;
        assert_eq!(to, second);
        assert_eq!(
            msg.to_string(),
            r#"{"t":"told","value":{"cursor":[1,2.5]}}"#
        );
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
