// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Opus as another crate sees it.

use std::sync::Arc;

use arca::Lane;
use compendium::testkit::Shelf;
use opus::ops::{RunHandlers, RunStart, RunStartAnswer, RunStartArgs};
use opus::testkit::Scripted;
use opus::{Opus, RunEnd, RunState};
use prima::json::Value;
use prima::testkit::contracts_json;
use prima::{AdmissionEntry, Class, Generation, Refusal, TurnId};
use sanctum::testing::{Admittance, AllowGate, Parts, athanor_of, people};
use sanctum::{Admitted, Caller, Execution, TurnProof};
use serde_json::json;

fn opus(script: &Scripted) -> (Arc<sanctum::Sanctum>, Opus) {
    let sanctum = Arc::new(AllowGate::default().sanctum(Parts::default()));
    let compendium = Arc::new(Shelf::default().compendium(sanctum.clone()));
    let opus = script.opus(sanctum.clone(), compendium);
    (sanctum, opus)
}

/// As a step of a turn starts one.
async fn start() -> Admitted<RunStart> {
    let (turn, fence) = (TurnId::mint(1, [1; 10]), Generation::FIRST);
    let proof = TurnProof::attest(turn, people().seated[0], fence, Some(fence)).unwrap();
    let args: RunStartArgs = serde_json::from_value(json!({
        "entry": "r:local.http", "function": "api#fetch", "input": { "url": "https://example.com" }
    }))
    .unwrap();
    let Admittance { call, .. } = AllowGate::admit::<RunStart>(&Caller::turn(proof), &args).await;
    // The step that asked is known by its fence as far as the run it starts.
    assert_eq!(call.execution(), Some(Execution::Turn { turn, fence }));
    call
}

#[tokio::test]
async fn a_scripted_run_goes_as_the_test_says() {
    let done = RunEnd::Completed(Value::from("a page"));
    let script = Scripted::default().then(Ok(RunState::Running));
    let (sanctum, opus) = opus(&script);
    let RunStartAnswer::Started { run } = RunHandlers::start(&opus, start().await).await.unwrap();
    assert_eq!(script.started()[0].function, "api#fetch");
    assert_eq!(
        script.started()[0].input.get("url").unwrap().as_text(),
        Some("https://example.com")
    );
    assert_eq!(script.view(run).unwrap().state, RunState::Running);

    script.ends(run, done.clone());
    // Ending what has ended changes nothing.
    let opus = Arc::new(opus);
    let state = sanctum.store().write(Lane::Normal, move |tx| {
        let grant = arca::testkit::athanor(tx, athanor_of(people().seated[0]));
        let rows = tx.athanor(&grant);
        opus.runs().end(&rows, run)?;
        Ok::<_, Refusal>(opus.runs().get(&rows, run)?.map(|view| view.state))
    });
    assert_eq!(state.await, Ok(Some(RunState::Ended(done))));

    let (_, opus) = self::opus(&script);
    let past = opus.runs().start(start().await).await;
    assert_eq!(past.unwrap_err().class, Class::Unavailable);
}

#[test]
fn host_calls_are_answered_under_the_contracts_entry() {
    let table = contracts_json("admission.json");
    let entries = table["entries"].as_array().unwrap();
    let served: Vec<_> = entries
        .iter()
        .filter(|entry| entry["served_by"] == "opus")
        .collect();
    assert_eq!(served.len(), 1);
    assert_eq!(served[0]["name"], opus::HOST_API.name());
    assert_eq!(opus::HOST_API, AdmissionEntry::HostApi);
    let route = format!("POST {}*", prima::locus::host_api::ROUTES);
    assert_eq!(served[0]["routes"], json!([route]));
}
