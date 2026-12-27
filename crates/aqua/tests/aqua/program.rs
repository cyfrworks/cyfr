// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A program that thinks for a turn: one of its person's own, in a session
//! of its own, told the question and what its calls came to.

use std::sync::{Arc, Mutex};

use aqua::ops::{CrewHandlers, CrewSet, CrewSetAnswer};
use opus::ops::{ProgramCreate, ProgramHandlers};
use opus::testkit::locus::backends::FakeBackends;
use opus::testkit::programs::brain::FakeBrain;
use prima::ScopeSet;
use sanctum::testing::person;
use serde_json::{Value, json};

use super::turns::{Home, home_with_programs, lines, me, raw};

const COMMAND: &str = "cyfr-claude-code";

/// A home whose person's Aqua thinks with a program of theirs, which
/// answers what it is told as `script` says, and the service it runs at.
async fn thinking(
    script: impl Fn(&Value) -> Option<Vec<Value>> + Send + Sync + 'static,
) -> (Home, FakeBrain, FakeBackends) {
    let backends = FakeBackends::serve().await;
    let home = home_with_programs(backends.endpoint());
    let program = FakeBrain::scripted(&backends, COMMAND, script);
    let thinker = json!({
        "program": "thinker", "way": "brain", "command": COMMAND,
        "folder": { "kept": { "megabytes": 64 } },
    });
    let (caller, opus) = (person(me()), home.opus.clone());
    let made = home.sanctum.gate().answer::<ProgramCreate>(
        &caller,
        raw(&thinker, "p1"),
        |call| Box::pin(async move { ProgramHandlers::create(&*opus, call).await }),
        sanctum::unrepeatable,
    );
    made.await.unwrap();
    let with = json!({ "name": "aqua", "brain": { "program": { "name": "thinker" } } });
    let call = home
        .sanctum
        .gate()
        .admit::<CrewSet>(&caller, raw(&with, "c1"));
    let set = CrewHandlers::set(&*home.aqua, call.await.unwrap()).await;
    assert!(matches!(set, Ok(CrewSetAnswer::Set { .. })));
    (home, program, backends)
}

#[tokio::test]
async fn a_program_answers_a_turn_and_rests_for_the_threads_next() {
    let (home, program, _service) = thinking(|_| None).await;
    let thread = home.say("k1", "Hello.").await;
    home.carry().await;
    let read = home.read(me(), thread).await;
    let said = [(1, "person: Hello."), (3, "aqua: Hello."), (4, "Answered")];
    assert_eq!(read, lines(said));
    // It is told who it is and what it may call, once.
    let started = program.heard("start");
    assert_eq!(started.len(), 1);
    assert!(
        started[0]["system"]
            .as_str()
            .unwrap()
            .contains("You are Aqua")
    );
    let tools = started[0]["tools"].as_array().unwrap();
    let named: Vec<_> = tools
        .iter()
        .map(|it| it["name"].as_str().unwrap())
        .collect();
    assert!(
        named.contains(&"note-add") && named.contains(&"place_card"),
        "{named:?}"
    );

    // The thread's next turn goes on with it, in the session it had.
    home.say("k2", "Again.").await;
    home.carry().await;
    let read = home.read(me(), thread).await;
    assert_eq!(
        read[read.len() - 2..],
        lines([(7, "aqua: Again."), (8, "Answered")])
    );
    let told = program.told();
    let names: Vec<_> = told.iter().map(|it| it["t"].as_str().unwrap()).collect();
    assert_eq!(names, ["start", "work", "post", "work", "post"]);
}

#[tokio::test]
async fn what_a_program_calls_goes_through_the_gate_and_it_is_told_what_came_of_it() {
    let asked = Arc::new(Mutex::new(Value::Null));
    let post = asked.clone();
    let (home, program, _service) = thinking(move |told| {
        let accepted = json!({ "t": "accepted", "id": told["id"] });
        match told["t"].as_str() {
            Some("post") => {
                *post.lock().unwrap() = told["id"].clone();
                let calls =
                    json!({ "t": "ask", "ask": "k1", "name": "note-list", "arguments": {} });
                Some(vec![accepted, calls])
            }
            Some("answer") => {
                let id = post.lock().unwrap().clone();
                Some(vec![
                    accepted,
                    json!({ "t": "said", "message": "m1", "text": "You have no notes." }),
                    json!({ "t": "idle", "answered": [id], "stop": "end_turn" }),
                ])
            }
            _ => None,
        }
    })
    .await;
    home.tool_says(&json!({ "notes": { "notes": [] } }), ScopeSet::new());
    let thread = home.say("k1", "What do I know?").await;
    home.carry().await;
    assert_eq!(home.tools_asked(), ["note.list"]);
    let answered = program.heard("answer");
    assert_eq!(answered.len(), 1);
    assert_eq!(answered[0]["ask"], "k1");
    assert_eq!(answered[0]["is_error"], false);
    let read = home.read(me(), thread).await;
    let said = [(3, "aqua: You have no notes."), (4, "Answered")];
    assert_eq!(read[1..], lines(said));
}
