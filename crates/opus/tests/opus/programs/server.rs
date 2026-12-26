// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A program that is a server of tools, from the moment its person connects
//! it: started once, greeted once, and shared by whoever asks it something.

#[path = "server/declared.rs"]
mod declared;

use std::sync::Mutex;

use opus::ops::{ToolserverCall, ToolserverCreate, ToolserverHandlers, ToolserverList};
use opus::testkit::locus::backends::{Code, Operation};

use super::*;

/// What such a program was told so far, by every process of it.
#[derive(Clone, Default)]
struct Told(Arc<Mutex<Vec<Value>>>);

impl Told {
    fn methods(&self) -> Vec<String> {
        let told = self.0.lock().unwrap();
        let method = |it: &Value| it["method"].as_str().unwrap_or("answer").to_owned();
        told.iter().map(method).collect()
    }

    fn last(&self) -> Value {
        self.0.lock().unwrap().last().unwrap().clone()
    }

    /// Plays a server with one tool, which says its arguments back. `hold`
    /// is answered by nothing, `die` ends it, and `ask` has it ask CYFR for
    /// something of its own first.
    fn plays(&self, home: &Home) {
        let told = self.clone();
        home.backends.plays("the-server", move || {
            let told = told.clone();
            move |heard: Heard<'_>| {
                let Heard::Line(line) = heard else {
                    return Vec::new();
                };
                let said: Value = serde_json::from_str(line).unwrap();
                told.0.lock().unwrap().push(said.clone());
                let answers = |result: Value| {
                    let answer = json!({ "jsonrpc": "2.0", "id": said["id"], "result": result });
                    Does::line(&answer.to_string())
                };
                match said["method"].as_str() {
                    Some("initialize") => vec![
                        Does::line("listening"),
                        answers(json!({ "capabilities": { "tools": {} } })),
                    ],
                    Some("tools/list") => vec![answers(json!({ "tools": [{
                        "name": "echo", "inputSchema": { "type": "object" },
                    }] }))],
                    Some("tools/call") => match said["params"]["arguments"]["do"].as_str() {
                        Some("hold") => Vec::new(),
                        Some("die") => vec![Does::Exits(1)],
                        Some("ask") => vec![
                            Does::line(r#"{"jsonrpc":"2.0","id":"r1","method":"roots/list"}"#),
                            answers(json!({ "content": [said["params"]["arguments"]] })),
                        ],
                        _ => vec![answers(json!({ "content": [said["params"]["arguments"]] }))],
                    },
                    _ => Vec::new(),
                }
            }
        });
    }
}

fn server() -> Value {
    json!({ "program": "tools", "way": "mcp", "command": "the-server",
        "folder": { "scratch": {} } })
}

impl Home {
    async fn connects(&self) -> Result<Value, GateRejection> {
        let first = self.opus.clone();
        let args = json!({ "server": "mine", "at": { "program": "tools" } });
        let answered = self.sanctum.gate().answer::<ToolserverCreate>(
            &self.who,
            raw(&args),
            |call| Box::pin(async move { ToolserverHandlers::create(&*first, call).await }),
            sanctum::unrepeatable,
        );
        Ok(read(answered.await?.get()))
    }

    /// Uses the server's tool with `arguments`.
    async fn uses(&self, arguments: Value) -> Result<Value, GateRejection> {
        let first = self.opus.clone();
        let args = json!({ "server": "mine", "tool": "echo", "arguments": arguments });
        let answered = self.sanctum.gate().answer::<ToolserverCall>(
            &self.who,
            raw(&args),
            |call| Box::pin(async move { ToolserverHandlers::call(&*first, call).await }),
            sanctum::unrepeatable,
        );
        let answer = read(answered.await?.get());
        let content = answer["returned"]["content"].as_str().unwrap();
        Ok(read(content)["content"].take())
    }

    async fn server_stands(&self) -> Value {
        let first = self.opus.clone();
        let answered = self.sanctum.gate().answer::<ToolserverList>(
            &self.who,
            raw(&json!({})),
            |call| Box::pin(async move { ToolserverHandlers::list(&*first, call).await }),
            sanctum::unrepeatable,
        );
        read(answered.await.unwrap().get())["servers"]["servers"][0].take()
    }

    /// One with such a program, connected and asked what it offers.
    async fn with_server() -> (Self, Told) {
        let (home, told) = (Self::open().await, Told::default());
        told.plays(&home);
        home.creates(&server()).await.unwrap();
        home.connects().await.unwrap();
        (home, told)
    }
}

const GREETED: [&str; 3] = ["initialize", "notifications/initialized", "tools/list"];

#[tokio::test]
async fn a_program_is_started_and_greeted_once_and_its_tools_are_used() {
    let (home, told) = Home::with_server().await;
    let said = home.uses(json!({ "a": 1 })).await.unwrap();
    assert_eq!(said, json!([{ "a": 1 }]));
    assert_eq!(home.server_stands().await["state"], "connected");
    // It was asked what it offers, and then greeted as whoever used it: the
    // program itself heard one greeting.
    let mut heard = GREETED.map(str::to_owned).to_vec();
    heard.push("tools/call".to_owned());
    assert_eq!(told.methods(), heard);
    assert_eq!(home.backends.running().len(), 1);
    // A request of its own is told that nothing of the kind is done here.
    home.uses(json!({ "do": "ask" })).await.unwrap();
    let own = told.last();
    assert_eq!(
        (&own["id"], &own["error"]["code"]),
        (&json!("r1"), &json!(-32_601))
    );
    // It is a session of the program like any other.
    assert_eq!(home.stands().await.0, "open");
}

/// Each of two at once is given its own answer, whoever of them reads it.
#[tokio::test]
async fn two_uses_at_once_each_have_their_own_answer() {
    let (home, _told) = Home::with_server().await;
    home.uses(json!({})).await.unwrap();
    let uses = |at: u32| home.uses(json!({ "at": at }));
    let (one, two, three) = tokio::join!(uses(1), uses(2), uses(3));
    for (at, said) in [one, two, three].into_iter().enumerate() {
        assert_eq!(said.unwrap(), json!([{ "at": at + 1 }]));
    }
    assert_eq!(home.backends.running().len(), 1);
}

/// Whoever was known to a process that is gone is known to nobody, and the
/// next is greeted anew. A use whose program ended under it may have been
/// done, and is not made again.
#[tokio::test]
async fn a_program_that_ended_is_started_again_for_the_next_use() {
    let (home, told) = Home::with_server().await;
    home.uses(json!({})).await.unwrap();
    let no = home.uses(json!({ "do": "die" })).await.unwrap_err();
    assert_eq!(no.class(), Class::Uncertain);
    assert_eq!(home.stands().await.0, "ended");
    let before = told.methods().len();
    assert_eq!(
        home.uses(json!({ "b": 2 })).await.unwrap(),
        json!([{ "b": 2 }])
    );
    let again = told.methods().split_off(before);
    assert_eq!(
        again,
        ["initialize", "notifications/initialized", "tools/call"]
    );
    assert_eq!(home.backends.running().len(), 1);
    // One that ended while nobody asked it anything was given nothing: the
    // next use is made of another.
    let (process, _) = home.backends.running().remove(0);
    home.backends.has(&process, vec![Does::Dies]);
    assert_eq!(
        home.uses(json!({ "e": 5 })).await.unwrap(),
        json!([{ "e": 5 }])
    );
}

/// What was sent and not answered by the service may have been read.
#[tokio::test]
async fn a_use_whose_sending_was_not_answered_is_uncertain() {
    let (home, told) = Home::with_server().await;
    home.uses(json!({})).await.unwrap();
    // The first says whether it still runs, and the second is the use.
    home.backends.passes(Operation::Send);
    home.backends.refuses(Operation::Send, Code::Unavailable);
    let no = home.uses(json!({ "c": 2 })).await.unwrap_err();
    assert_eq!(refused(&no), (Class::Unavailable, "programs_unavailable"));
    // Neither is heard to have been taken.
    home.backends.loses(Operation::Send);
    home.backends.loses(Operation::Send);
    let no = home.uses(json!({ "c": 3 })).await.unwrap_err();
    assert_eq!(no.class(), Class::Uncertain);
    let calls = told.methods().into_iter().filter(|it| it == "tools/call");
    assert_eq!(calls.count(), 2);
}

/// The service starts again under it: nothing was done, so the use is made
/// of a new process.
#[tokio::test]
async fn a_program_is_started_on_the_service_s_next_start() {
    let (home, told) = Home::with_server().await;
    home.uses(json!({})).await.unwrap();
    home.backends.starts_again();
    assert_eq!(
        home.uses(json!({ "d": 4 })).await.unwrap(),
        json!([{ "d": 4 }])
    );
    assert_eq!(
        told.methods()
            .iter()
            .filter(|it| *it == "initialize")
            .count(),
        2
    );
}

/// Only a program that is used as one is a server, and one that is gone is
/// none any more.
#[tokio::test]
async fn a_program_that_is_no_server_is_not_connected() {
    let home = Home::open().await;
    let mut terminal = server();
    terminal["way"] = "terminal".into();
    home.creates(&terminal).await.unwrap();
    let no = home.connects().await.unwrap_err();
    assert_eq!(
        refused(&no),
        (Class::NotFound, "tool_server_program_not_found")
    );
    let (home, _told) = Home::with_server().await;
    home.uses(json!({})).await.unwrap();
    home.deletes("tools").await.unwrap();
    let no = home.uses(json!({})).await.unwrap_err();
    assert_eq!(
        refused(&no),
        (Class::NotFound, "tool_server_program_not_found")
    );
}
