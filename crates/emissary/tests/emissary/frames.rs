// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What an open tincture's frame asks, carried by the kernel that shows it
//! and judged by the frame's own row.

use opus::testkit::Scripted;
use opus::{RunEnd, RunState};
use prima::json;
use prima::{Class, Reason, Refusal};
use sanctum::testing::FakeCustody;
use serde_json::{Value, json};

use crate::support::{House, Kernel, WEATHER, WITHIN};

const HTTP: &str = "r:local.http:2.0.4";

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
    for id in 0..17 {
        kernel.says(&invoke(&frame, id, HTTP)).await;
    }
    let (_, msg) = told(&mut kernel).await;
    assert_eq!(
        (&msg["id"], &msg["refusal"]["class"]),
        (&json!(16), &json!("rate_limited"))
    );
    started(&house, 16).await;
}
