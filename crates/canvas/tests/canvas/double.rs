// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The canvas that stands in for this one in others' tests answers a batch
//! as `canvas_ops.json` says that a home does.

use std::sync::Arc;

use canvas::ops::{CanvasAct, CanvasApply, CanvasHandlers, CanvasRead};
use canvas::testkit::FakeCanvas;
use prima::testkit::contracts_json;
use prima::{CardId, Catalog, Generation, PersonId, Refusal, ThreadId, ThreadRef, TurnId};
use sanctum::testing::{AllowGate, Fences, Parts, people, person};
use sanctum::{Caller, Sanctum, TurnClaim};
use serde_json::{Value as Json, json};

use super::support::raw;

struct Double {
    sanctum: Sanctum,
    fences: Fences,
    canvas: FakeCanvas,
}

fn thread() -> ThreadRef {
    ThreadRef::Own(ThreadId::mint(1, [1; 10]))
}

impl Double {
    fn new() -> Self {
        let fences = Fences::default();
        let sanctum = AllowGate::default().sanctum(Parts {
            catalog: canvas::ops::declare(Catalog::default()),
            fences: Arc::new(fences.clone()),
            ..Parts::default()
        });
        Self {
            sanctum,
            fences,
            canvas: FakeCanvas::default(),
        }
    }

    /// A step of a turn of `somebody`'s.
    fn aqua(&self, somebody: PersonId) -> Caller {
        let turn = TurnId::mint(1, [1; 10]);
        let claim = TurnClaim::new(turn, Generation::FIRST, somebody, None);
        let caller = Caller::Turn(claim);
        self.fences.open(somebody, caller.execution().unwrap());
        caller
    }

    async fn applies(&self, caller: &Caller, base: &Json, ops: &Json) -> Result<Json, Refusal> {
        let args = json!({ "thread": thread(), "base": base, "ops": ops });
        let gate = self.sanctum.gate();
        let call = gate.admit::<CanvasApply>(caller, raw(&args)).await.unwrap();
        let answer = self.canvas.apply(call).await?;
        Ok(serde_json::to_value(answer).unwrap())
    }

    async fn reads(&self, caller: &Caller) -> Json {
        let args = json!({ "thread": thread() });
        let gate = self.sanctum.gate();
        let call = gate.admit::<CanvasRead>(caller, raw(&args)).await.unwrap();
        serde_json::to_value(self.canvas.read(call).await.unwrap()).unwrap()
    }
}

/// `case` as if its two people were two of those the Gate knows here.
fn by_people(case: &Json) -> Json {
    let [me, other] = [people().seated[0], people().seated[1]];
    let names = [
        ("usr_01a09fee-045b-770b-b745-a62792bb8798", me),
        ("usr_01a09fee-045b-770b-b745-a62792bb8799", other),
    ];
    let text = names.iter().fold(case.to_string(), |text, (name, is)| {
        text.replace(name, &is.to_string())
    });
    serde_json::from_str(&text).unwrap()
}

#[tokio::test]
async fn it_answers_every_batch_as_a_home_does() {
    let cases = contracts_json("vectors/canvas_ops.json")["cases"].as_array();
    // What a file is, the real one reads of its bytes, and the vector says.
    let cases = cases.unwrap().iter().filter(|it| it.get("files").is_none());
    let mut count = 0;
    for case in cases {
        count += 1;
        let case = by_people(case);
        let double = Double::new();
        for (nth, step) in case["steps"].as_array().unwrap().iter().enumerate() {
            let somebody = step["by"]["person"].as_str().unwrap().parse().unwrap();
            let caller = match step["by"]["through"].as_str() {
                Some("aqua") => double.aqua(somebody),
                _ => person(somebody),
            };
            let came = double.applies(&caller, &step["base"], &step["ops"]).await;
            let came = came.unwrap_or_else(
                |why| json!({ "refused": { "class": why.class, "reason": why.reason.as_str() } }),
            );
            assert_eq!(came, step["came"], "{}: {nth}", case["name"]);
        }
    }
    assert!(count > 10, "{count}");
}

/// Somebody else draws first, a batch is asked about, and a control is used,
/// as a test says.
#[tokio::test]
async fn it_does_what_a_test_has_it_do() {
    let double = Double::new();
    let [me, other] = [people().seated[0], people().seated[1]];
    let aqua = double.aqua(me);
    let button =
        |label: &str| json!([{ "add": { "node": "go", "is": { "button": { "label": label } } } }]);
    let theirs = json!({ "thread": thread(), "base": 0, "ops": button("Theirs") });
    double
        .canvas
        .draws_first(other, serde_json::from_value(theirs).unwrap());
    let came = double
        .applies(&aqua, &json!(0), &button("Mine"))
        .await
        .unwrap();
    assert_eq!(came["changed"]["newer"][0]["by"]["person"], json!(other));
    let card = CardId::mint(1, [5; 10]);
    double.canvas.asks(card);
    let came = double
        .applies(&aqua, &json!(1), &button("Mine"))
        .await
        .unwrap();
    assert_eq!(came, json!({ "asked": { "card": card } }));

    let node = double.reads(&aqua).await["canvas"]["nodes"][0].clone();
    assert_eq!(node["is"]["button"]["label"], "Theirs");
    let presses =
        json!({ "thread": thread(), "node": "go", "seen": node["face"], "did": { "pressed": {} } });
    let gate = double.sanctum.gate();
    let call = gate.admit::<CanvasAct>(&person(me), raw(&presses)).await;
    let acted = double.canvas.act(call.unwrap()).await.unwrap();
    let acted = serde_json::to_value(acted).unwrap();
    assert_eq!(acted, json!({ "acted": { "revision": 2, "told": true } }));
    let node = double.reads(&aqua).await["canvas"]["nodes"][0].clone();
    assert_eq!(node["acted"], json!({ "people": 1, "last": 2 }));
}
