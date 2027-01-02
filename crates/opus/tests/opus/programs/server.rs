// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A program that is a server of tools, from the moment its person connects
//! it: started once, greeted once, and shared by whoever asks it something.

#[path = "server/declared.rs"]
mod declared;

use std::cell::Cell;
use std::pin::pin;
use std::sync::Mutex;

use arca::testkit::read_by_hand;
use opus::ops::{
    ProgramErrors, ToolserverCall, ToolserverCheck, ToolserverCreate, ToolserverDelete,
    ToolserverHandlers, ToolserverInspect, ToolserverList, ToolserverUpdate,
};
use opus::testkit::locus::backends::{Code, Operation};

use super::dropped::held;
use super::*;
use crate::support::Folder;

/// How such a program answers whoever greets it.
#[derive(Clone, Copy, Default)]
pub(super) enum Greets {
    #[default]
    Well,
    Badly,
    /// With more than is read.
    Much,
    Never,
}

/// More values than an answer has, in few bytes, and more depth than one has.
const MUCH: [&str; 2] = ["many", "deep"];

/// The answer to `id` that is so much.
fn much(id: &Value, how: &str) -> Does {
    let much = match how {
        "many" => format!("[{}]", vec!["0"; 1 << 18].join(",")),
        _ => format!("{}{}", "[".repeat(200), "]".repeat(200)),
    };
    Does::line(&format!(r#"{{"jsonrpc":"2.0","result":{much},"id":{id}}}"#))
}

/// What such a program was told so far, by every process of it, and how it
/// answers its greeting from here on.
#[derive(Clone, Default)]
pub(super) struct Told(Arc<Mutex<Vec<Value>>>, Arc<Mutex<Greets>>);

impl Told {
    pub(super) fn methods(&self) -> Vec<String> {
        let told = self.0.lock().unwrap();
        let method = |it: &Value| it["method"].as_str().unwrap_or("answer").to_owned();
        told.iter().map(method).collect()
    }

    /// How often a process of it was greeted.
    pub(super) fn greeted(&self) -> usize {
        let greeted = self.methods().into_iter().filter(|it| it == "initialize");
        greeted.count()
    }

    /// What its tool was used with, each time it was.
    pub(super) fn calls(&self) -> Vec<String> {
        let told = self.0.lock().unwrap();
        let calls = told.iter().filter(|it| it["method"] == "tools/call");
        calls
            .map(|it| it["params"]["arguments"].to_string())
            .collect()
    }

    /// Waits until what it was told is so.
    pub(super) async fn until(&self, is_so: impl Fn(&Self) -> bool) {
        while !is_so(self) {
            tokio::task::yield_now().await;
        }
    }

    pub(super) fn greets_with(&self, greets: Greets) {
        *self.1.lock().unwrap() = greets;
    }

    /// The answer to the greeting it was given last.
    pub(super) fn greets_at_last(&self) -> Does {
        let answer = json!({ "jsonrpc": "2.0", "id": self.asked("initialize")["id"],
            "result": { "capabilities": { "tools": {} } } });
        Does::line(&answer.to_string())
    }

    /// What it was asked last by this name.
    fn asked(&self, method: &str) -> Value {
        let told = self.0.lock().unwrap();
        let asked = told.iter().rev().find(|it| it["method"] == method);
        asked.unwrap().clone()
    }

    pub(super) fn last(&self) -> Value {
        self.0.lock().unwrap().last().unwrap().clone()
    }

    /// Plays a server with one tool, which says its arguments back. `hold`
    /// is answered by nothing, `die` ends it badly, `crash` too once it said
    /// why where errors go, and `stop` well, `leave` ends it well once it has
    /// answered, `many` and `deep` are answered with more than is read, and
    /// `ask` has it ask CYFR for
    /// something of its own first. For `consult` it waits until that was
    /// answered.
    pub(super) fn plays(&self, home: &Home) {
        let told = self.clone();
        home.backends.plays("the-server", move || {
            let told = told.clone();
            let mut consulting: Vec<Value> = Vec::new();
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
                let own = |it: &Value| said["id"] == format!("own-{}", it["id"]);
                if let Some(at) = consulting.iter().position(own) {
                    let of = consulting.remove(at);
                    let answer = json!({ "jsonrpc": "2.0", "id": of["id"],
                        "result": { "content": [of["params"]["arguments"]] } });
                    return vec![Does::line(&answer.to_string())];
                }
                let greets = *told.1.lock().unwrap();
                match (said["method"].as_str(), greets) {
                    (Some("initialize"), Greets::Never) => Vec::new(),
                    (Some("initialize"), Greets::Badly) => {
                        let error = json!({ "code": -32_603, "message": "Not yet." });
                        let answer = json!({ "jsonrpc": "2.0", "id": said["id"], "error": error });
                        vec![Does::line(&answer.to_string())]
                    }
                    (Some("initialize"), Greets::Much) => vec![much(&said["id"], "many")],
                    (Some("initialize"), Greets::Well) => vec![
                        Does::line("listening"),
                        answers(json!({ "capabilities": { "tools": {} } })),
                    ],
                    (Some("tools/list"), _) => vec![answers(json!({ "tools": [{
                        "name": "echo", "inputSchema": { "type": "object" },
                    }] }))],
                    (Some("tools/call"), _) => match said["params"]["arguments"]["do"].as_str() {
                        Some("hold") => Vec::new(),
                        Some("die") => vec![Does::Exits(1)],
                        Some("crash") => {
                            let why = said["params"]["arguments"]["why"].as_str();
                            let why = why.unwrap_or("boom: no such file\n").to_owned();
                            vec![Does::Complains(why.into_bytes()), Does::Exits(1)]
                        }
                        // It answers once it was answered itself.
                        Some("consult") => {
                            let asks = json!({ "jsonrpc": "2.0", "method": "roots/list",
                                "id": format!("own-{}", said["id"]) });
                            consulting.push(said.clone());
                            vec![Does::line(&asks.to_string())]
                        }
                        Some(how) if MUCH.contains(&how) => vec![much(&said["id"], how)],
                        // What has its number and says nothing of it, and
                        // then its answer.
                        Some("stray") => {
                            let (id, much) = (&said["id"], vec!["0"; 1 << 18].join(","));
                            let stray = format!(r#"{{"jsonrpc":"2.0","id":{id},"x":[{much}]}}"#);
                            let answer = json!({ "content": [said["params"]["arguments"]] });
                            vec![Does::line(&stray), answers(answer)]
                        }
                        Some("stop") => vec![Does::Exits(0)],
                        Some("leave") => {
                            let answer = json!({ "content": [said["params"]["arguments"]] });
                            vec![answers(answer), Does::Exits(0)]
                        }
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

pub(super) fn server() -> Value {
    json!({ "program": "tools", "way": "mcp", "command": "the-server",
        "folder": { "scratch": {} } })
}

impl Home {
    /// Connects the program as the server `mine`, and signs for it where its
    /// person is asked to.
    pub(super) async fn connects(&self) -> Result<Value, GateRejection> {
        let args = json!({ "server": "mine", "at": { "program": "tools" } });
        let connects = async |raw: RawCall| {
            let first = self.opus.clone();
            let answered = self.sanctum.gate().answer::<ToolserverCreate>(
                &self.who,
                raw,
                |call| Box::pin(async move { ToolserverHandlers::create(&*first, call).await }),
                sanctum::unrepeatable,
            );
            Ok::<_, GateRejection>(read(answered.await?.get()))
        };
        match connects(raw(&args)).await {
            Err(why) if why.card().is_some() => {
                let card = why.card().unwrap();
                signs(&self.sanctum, &self.who, card).await;
                let signed = RawCall {
                    confirmation: Some(card),
                    ..raw(&args)
                };
                connects(signed).await
            }
            said => said,
        }
    }

    /// Uses the server's tool with `arguments`.
    pub(super) async fn uses(&self, arguments: Value) -> Result<Value, GateRejection> {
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

    /// Has the server be asked what it offers.
    async fn checks(&self) -> Result<Value, GateRejection> {
        let first = self.opus.clone();
        let answered = self.sanctum.gate().answer::<ToolserverCheck>(
            &self.who,
            raw(&json!({ "server": "mine" })),
            |call| Box::pin(async move { ToolserverHandlers::check(&*first, call).await }),
            sanctum::unrepeatable,
        );
        Ok(read(answered.await?.get()))
    }

    /// How the server `mine` stands, as its person's page lists it: nothing is
    /// asked of it.
    async fn as_listed(&self) -> Value {
        let first = self.opus.clone();
        let answered = self.sanctum.gate().answer::<ToolserverList>(
            &self.who,
            raw(&json!({})),
            |call| Box::pin(async move { ToolserverHandlers::list(&*first, call).await }),
            sanctum::unrepeatable,
        );
        read(answered.await.unwrap().get())["servers"]["servers"][0].clone()
    }

    /// Has the home ask by itself each server that is due.
    async fn asks_by_itself(&self) {
        self.opus.start();
        let (cancel, rounds) = self.tasks.take("opus.tool_servers").unwrap();
        cancel.cancel();
        rounds.await;
        self.tasks.settle().await;
    }

    async fn disconnects(&self, server: &str) {
        let seen = self.server_revision(server).await;
        let first = self.opus.clone();
        let answered = self.sanctum.gate().answer::<ToolserverDelete>(
            &self.who,
            raw(&json!({ "server": server, "seen": seen })),
            |call| Box::pin(async move { ToolserverHandlers::delete(&*first, call).await }),
            sanctum::unrepeatable,
        );
        answered.await.unwrap();
    }

    /// The revision `server` is at now.
    async fn server_revision(&self, server: &str) -> Value {
        let first = self.opus.clone();
        let listed = self.sanctum.gate().answer::<ToolserverInspect>(
            &self.who,
            raw(&json!({ "server": server })),
            |call| Box::pin(async move { ToolserverHandlers::inspect(&*first, call).await }),
            sanctum::unrepeatable,
        );
        read(listed.await.unwrap().get())["server"]["revision"].take()
    }

    /// Has `server` be `program`, whatever it was.
    pub(super) async fn moves(&self, server: &str, program: &str) {
        let seen = self.server_revision(server).await;
        let first = self.opus.clone();
        let args = json!({ "server": server, "seen": seen, "at": { "program": program } });
        let moved = self.sanctum.gate().answer::<ToolserverUpdate>(
            &self.who,
            raw(&args),
            |call| Box::pin(async move { ToolserverHandlers::update(&*first, call).await }),
            sanctum::unrepeatable,
        );
        moved.await.unwrap();
    }

    async fn errors_of(&self, program: &str) -> Value {
        let first = self.opus.clone();
        let answered = self.sanctum.gate().answer::<ProgramErrors>(
            &self.who,
            raw(&json!({ "program": program })),
            |call| Box::pin(async move { ProgramHandlers::errors(&*first, call).await }),
            sanctum::unrepeatable,
        );
        read(answered.await.unwrap().get())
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
    pub(super) async fn with_server() -> (Self, Told) {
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
    told.until(|told| told.last()["id"] == "r1").await;
    let own = told.last();
    assert_eq!(own["error"]["code"], json!(-32_601));
    // It is a session of the program like any other.
    assert_eq!(home.stands().await.0, "open");
}

/// A server that is disconnected leaves nothing running of the program it was,
/// which stays, and is used by whoever connects it again.
#[tokio::test]
async fn a_server_that_is_disconnected_stops_its_program() {
    let (home, _told) = Home::with_server().await;
    let _speaks = home.speaks();
    home.uses(json!({})).await.unwrap();
    assert_eq!(home.lists().await[0]["sessions"][0]["way"], "mcp");
    home.disconnects("mine").await;
    home.backends.until_running(0).await;
    let left = &home.lists().await[0];
    assert_eq!(left["sessions"], json!([]));
    assert_eq!(left["ended"][0]["reason"], "It was closed.");
    home.connects().await.unwrap();
    home.uses(json!({ "a": 1 })).await.unwrap();
}

/// How often somebody began to ask a server of the home in `folder`.
fn begun(folder: &Path) -> u64 {
    let looks = read_by_hand(folder, "SELECT sum(looks) FROM opus_tool_asks");
    looks[0][0].1.parse().unwrap()
}

/// Two ask a server what it offers: one who has waited `waits` times as its
/// program is changed, and then one who asks it as it is since. The second is
/// told how it stands. So is the first, unless they had begun before the change:
/// they are told of that.
async fn asked_across_a_change(waits: usize) {
    let folder = Folder::new();
    let backends = FakeBackends::serve().await;
    let at = backends.address();
    let (home, told) = (Home::within(&folder, backends, at).await, Told::default());
    told.plays(&home);
    told.greets_with(Greets::Never);
    let made = home.signs_for(&server(), false).await;
    home.connects().await.unwrap();
    let at_first = begun(&folder);
    let mut later = pin!(home.checks());
    let (at_change, has_left) = (Cell::new(None), Cell::new(false));
    let first = held(home.checks(), waits, async {
        let changed = json!({ "program": "tools", "seen": made["created"]["revision"],
            "command": "the-server", "folder": { "scratch": {} },
            "environment": [{ "name": "TZ", "is": { "text": "UTC" } }] });
        home.signs_for(&changed, true).await;
        at_change.set(Some(begun(&folder)));
        let before = told.greeted();
        tokio::select! {
            _ = &mut later => panic!("it is not greeted yet"),
            () = told.until(|told| told.greeted() > before) => {}
        }
    });
    let first = async {
        let first = first.await;
        has_left.set(true);
        first
    };
    // The program answers once the first of them has left, who began before it
    // was changed, or asks it as it is as well.
    let answers = async {
        let both = || at_change.get().is_some_and(|at| begun(&folder) == at + 2);
        while !has_left.get() && !both() {
            tokio::time::sleep(std::time::Duration::from_millis(5)).await;
        }
        told.greets_with(Greets::Well);
        for (process, _) in home.backends.running() {
            home.backends.has(&process, vec![told.greets_at_last()]);
        }
    };
    let ((first, _), ()) = tokio::join!(first, answers);
    let connected = json!({ "checked": { "server": "mine", "state": "connected" } });
    assert_eq!(later.await.unwrap(), connected, "held at {waits}");
    let first = first.map_err(|why| refused(&why).1.to_owned());
    let has_begun = at_change.get() > Some(at_first);
    let expected = if has_begun {
        Err("server_changed".to_owned())
    } else {
        Ok(connected)
    };
    assert_eq!(first, expected, "held at {waits}");
}

/// Whoever had a server asked before its program was changed takes nothing from
/// whoever asks it as it is since, wherever the first of them was held up.
#[tokio::test]
async fn an_asking_from_before_a_change_of_its_program_costs_none_from_after_it() {
    let all = tokio::task::LocalSet::new();
    let asked = (0..MOST_WAITS).map(|waits| all.spawn_local(asked_across_a_change(waits)));
    let asked: Vec<_> = asked.collect();
    all.run_until(async {
        for asked in asked {
            asked.await.unwrap();
        }
    })
    .await;
}

/// More than whoever asks waits before their asking begins.
const MOST_WAITS: usize = 6;

/// So does one that is another program from then on.
#[tokio::test]
async fn a_server_that_is_somewhere_else_now_stops_the_program_it_was() {
    let (home, _told) = Home::with_server().await;
    let _speaks = home.speaks();
    let mut other = server();
    other["program"] = "others".into();
    home.creates(&other).await.unwrap();
    home.uses(json!({})).await.unwrap();
    home.moves("mine", "tools").await;
    assert_eq!(home.backends.running().len(), 1, "it is where it was");
    home.moves("mine", "others").await;
    home.backends.until_running(0).await;
    assert_eq!(home.lists().await.len(), 2);
}

/// Its person ends whatever runs of a program, also what is at no terminal.
#[tokio::test]
async fn a_session_of_a_server_of_tools_is_ended_by_its_person() {
    let (home, _told) = Home::with_server().await;
    let _speaks = home.speaks();
    home.uses(json!({})).await.unwrap();
    let session = home.lists().await[0]["sessions"][0]["session"].take();
    let session = RunId::parse(session.as_str().unwrap()).unwrap();
    home.closes("tools", session).await.unwrap();
    home.backends.until_running(0).await;
    assert_eq!(home.stands().await.0, "ended");
}

/// What a tool says as it breaks down goes to the teller as all does that a
/// program writes which is given a credential: written another way it is the
/// teller alone that knows it. What it cannot look through nobody is shown.
#[tokio::test(start_paused = true)]
async fn what_a_program_says_of_its_end_is_shown_without_its_credential() {
    let home = Home::showing(prima::teller::CredentialKind::ApiKey, server()).await;
    let told = Told::default();
    told.plays(&home);
    home.connects().await.unwrap();
    let encoded = super::teller::encoded(1);
    let crash = |why: &str| json!({ "do": "crash", "why": why });
    let why = format!("no {encoded} there\n");
    home.uses(crash(&why)).await.unwrap_err();
    let said = home.errors_of("tools").await;
    assert_eq!(said["said"]["text"], "no [REDACTED] there\n");

    // As much as is ever told was cut, maybe within one: it begins with a line.
    home.clock.advance_ms(2_000);
    let long = format!("{}\n{why}", "x".repeat(9_000));
    home.uses(crash(&long)).await.unwrap_err();
    let said = home.errors_of("tools").await;
    assert_eq!(said["said"]["text"], "no [REDACTED] there\n");
    home.clock.advance_ms(10_000);
    home.uses(crash(&"x".repeat(9_000))).await.unwrap_err();
    let unshown = home.errors_of("tools").await;
    assert_eq!(unshown["unshown"]["program"], "tools");

    home.clock.advance_ms(60_000);
    home.uses(json!({})).await.unwrap();
    home.teller().is_down(true);
    home.uses(crash(&why)).await.unwrap_err();
    let unshown = home.errors_of("tools").await;
    assert_eq!(unshown["unshown"]["program"], "tools");
}

/// A tool of a person's own that breaks down says why in its own words, to
/// them, and only for as long as there is a program that said it. One that
/// keeps a folder may say what they signed in with, and only how much is told.
#[tokio::test]
async fn a_program_that_crashed_says_why_in_its_own_words() {
    let (home, _told) = Home::with_server().await;
    let nothing = json!({ "nothing": { "program": "tools" } });
    home.uses(json!({ "do": "die" })).await.unwrap_err();
    assert_eq!(home.errors_of("tools").await, nothing);
    home.clock.advance_ms(2_000);
    home.uses(json!({ "do": "crash" })).await.unwrap_err();
    let said = home.errors_of("tools").await;
    assert_eq!(said["said"]["text"], "boom: no such file\n");
    // It is of the process that ended, whatever begins of the program after
    // it or goes on beside it.
    home.clock.advance_ms(4_000);
    home.uses(json!({})).await.unwrap();
    assert_eq!(home.errors_of("tools").await, said);
    home.opens("tools").await.unwrap();
    home.uses(json!({ "do": "crash" })).await.unwrap_err();
    let again = home.errors_of("tools").await;
    assert_eq!(again["said"]["text"], said["said"]["text"]);
    assert_ne!(again["said"]["at"], said["said"]["at"]);
    home.deletes("tools").await.unwrap();
    home.creates(&server()).await.unwrap();
    assert_eq!(home.errors_of("tools").await, nothing);

    home.deletes("tools").await.unwrap();
    let mut keeps = server();
    keeps["folder"] = json!({ "kept": { "megabytes": 16 } });
    home.creates(&keeps).await.unwrap();
    home.uses(json!({ "do": "crash" })).await.unwrap_err();
    let withheld = home.errors_of("tools").await;
    assert_eq!(withheld["withheld"]["bytes"], 19);
}

/// Each of several at once is given its own answer.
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

/// What a program is spoken with by can be cut off, as anything can that goes
/// on by itself. The program is over with it: nobody waits for one that no one
/// hears, and the next that uses it has it started again.
#[tokio::test]
async fn a_program_that_is_spoken_with_no_more_is_over() {
    let (home, told) = Home::with_server().await;
    let _speaks = home.speaks();
    let mut hangs = pin!(home.uses(json!({ "do": "hold" })));
    tokio::select! {
        _ = &mut hangs => unreachable!("nothing answers it"),
        () = told.until(|told| !told.calls().is_empty()) => {}
    }
    for (speaks, _) in home.speaking.lock().unwrap().drain(..) {
        speaks.cancel();
    }
    let soon = std::time::Duration::from_secs(5);
    let heard = tokio::time::timeout(soon, hangs).await;
    let heard = heard.expect("whoever waited hears that it is over");
    assert_eq!(heard.unwrap_err().class(), Class::Uncertain);
    let used = tokio::time::timeout(soon, home.uses(json!({ "b": 2 }))).await;
    let used = used.expect("another process of it is started");
    assert_eq!(used.unwrap(), json!([{ "b": 2 }]));
    assert_eq!(home.backends.running().len(), 1);
}

/// Whoever waits for an answer that is more than is read is told so as it
/// comes, and not once their time is up. Its program goes on for everybody
/// else.
#[tokio::test]
async fn an_answer_that_is_more_than_is_read_ends_its_own_wait_at_once() {
    let (home, told) = Home::with_server().await;
    let mut other = pin!(home.uses(json!({ "do": "hold" })));
    tokio::select! {
        _ = &mut other => unreachable!("nothing answers it"),
        () = told.until(|told| !told.calls().is_empty()) => {}
    }
    let process = home.backends.running().remove(0).0;
    let soon = std::time::Duration::from_secs(20);
    for how in MUCH {
        let used = tokio::select! {
            _ = &mut other => unreachable!("nothing answers it"),
            used = tokio::time::timeout(soon, home.uses(json!({ "do": how }))) => used,
        };
        let no = used.expect("it is told at once").unwrap_err();
        assert_eq!(refused(&no), (Class::Uncertain, "tool_use_unread"), "{how}");
    }
    for asked in [json!({ "do": "stray" }), json!({ "b": 2 })] {
        let used = home.uses(asked.clone()).await;
        assert_eq!(used.unwrap(), json!([asked]));
    }
    assert_eq!(home.backends.running().remove(0).0, process);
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
    // next use is made of another, once that is not held back any more.
    let (process, _) = home.backends.running().remove(0);
    home.backends.has(&process, vec![Does::Dies]);
    home.uses(json!({ "e": 4 })).await.unwrap_err();
    home.clock.advance_ms(2_000);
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

/// A tool call with possible delivery is lost even if its reader has
/// already seen the process end.
#[tokio::test]
async fn a_tool_call_with_uncertain_delivery_is_never_retried() {
    for reader_is_first in [false, true] {
        let (home, told) = Home::with_server().await;
        home.uses(json!({})).await.unwrap();
        let (process, _) = home.backends.running().remove(0);
        home.backends.passes(Operation::Send);
        home.backends.holds(Operation::Send);
        let sending = async {
            home.backends.until_heard(Operation::Send).await;
            if reader_is_first {
                home.backends.has(&process, vec![Does::Dies]);
                while home.stands().await.0 != "ended" {
                    tokio::task::yield_now().await;
                }
            }
            home.backends.refuses_held(Operation::Send, Code::Uncertain);
        };
        let (used, ()) = tokio::time::timeout(std::time::Duration::from_secs(5), async {
            tokio::join!(home.uses(json!({ "once": true })), sending)
        })
        .await
        .expect("the held call and the reader both finished");
        assert_eq!(used.unwrap_err().class(), Class::Uncertain);
        assert_eq!(told.greeted(), 1);
        assert_eq!(told.calls().len(), 1);
    }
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
    assert_eq!(told.greeted(), 2);
}

// --- Many who ask at once ---

/// Whoever is never answered holds up nobody who is, however many they are,
/// and neither does one who gave up.
#[tokio::test]
async fn whoever_is_never_answered_holds_up_nobody() {
    let (home, told) = Home::with_server().await;
    home.uses(json!({})).await.unwrap();
    let home = Arc::new(home);
    let mut hung = Vec::new();
    // One more and the Gate would let its person ask for nothing else.
    for at in 0..7 {
        let one = home.clone();
        hung.push(tokio::spawn(async move {
            one.uses(json!({ "do": "hold", "at": at })).await
        }));
    }
    let heard = |methods: &[String]| methods.iter().filter(|it| *it == "tools/call").count();
    while heard(&told.methods()) < 8 {
        tokio::task::yield_now().await;
    }
    let soon = std::time::Duration::from_secs(5);
    for at in 0..20 {
        if at == 10 {
            // Whoever reads for all of them just now goes with the first.
            hung.drain(..3).for_each(|it| it.abort());
        }
        let said = tokio::time::timeout(soon, home.uses(json!({ "at": at })));
        assert_eq!(said.await.unwrap().unwrap(), json!([{ "at": at }]));
    }
    assert!(hung.iter().all(|it| !it.is_finished()));
    hung.iter().for_each(|it| it.abort());
}

/// A program may ask for something of its own before it answers. It is told
/// that nothing of the kind is done here, whoever of those who ask it
/// something is still there, or it would wait for good.
#[tokio::test]
async fn a_program_that_asks_first_is_always_answered() {
    let (home, told) = Home::with_server().await;
    home.uses(json!({})).await.unwrap();
    let home = Arc::new(home);
    let soon = std::time::Duration::from_secs(5);
    let callers = (0..6).map(|caller| {
        let home = home.clone();
        tokio::spawn(async move {
            for at in 0..20 {
                let arguments = json!({ "do": "consult", "at": [caller, at] });
                let said = tokio::time::timeout(soon, home.uses(arguments.clone())).await;
                let said = said.unwrap_or_else(|_| panic!("{caller} waits at {at}"));
                assert_eq!(said.unwrap(), json!([arguments]));
            }
        })
    });
    let callers: Vec<_> = callers.collect();
    for caller in callers {
        caller.await.unwrap();
    }
    // The same where whoever asked is there no more.
    let calls = told.calls().len();
    tokio::select! {
        _ = home.uses(json!({ "do": "consult" })) => unreachable!("it is left at once"),
        () = told.until(|told| told.calls().len() > calls) => {}
    }
    let before = told.methods().len();
    let answered = told.until(|told| told.methods().len() > before);
    let answered = tokio::time::timeout(soon, answered).await;
    answered.expect("it is told that nothing of the kind is done here");
}

/// A program can end at any moment of a use: the process that was there, or
/// the one that is started for it. Where nothing of the use left yet it is
/// made of the next process, and where it may have, it is made of none, and
/// whoever asked is told that nobody knows. That a session ended is nothing
/// they are told: they never heard of one.
#[tokio::test]
async fn a_use_that_did_not_leave_is_made_of_the_next_process() {
    for is_there in [true, false] {
        let (home, told) = Home::with_server().await;
        let (mut done, mut unknown) = (0, 0);
        for waits in 0.. {
            let hangs = if is_there {
                // Whoever waits for an answer already hears of the end at once.
                let calls = told.calls().len();
                let hold = json!({ "do": "hold", "at": waits });
                let mut hangs = Box::pin(home.uses(hold));
                tokio::select! {
                    _ = &mut hangs => unreachable!("nothing answers it"),
                    () = told.until(|told| told.calls().len() > calls) => {}
                }
                Some(hangs)
            } else {
                // Another start of the service has no process of it.
                home.backends.starts_again();
                None
            };
            let ended = async {
                // It ran well for long enough to be started again at once.
                home.clock.advance_ms(5 * 60_000);
                for (process, _) in home.backends.running() {
                    home.backends.has(&process, vec![Does::Exits(0)]);
                }
                if let Some(hangs) = hangs {
                    assert_eq!(hangs.await.unwrap_err().class(), Class::Uncertain);
                }
            };
            let used = home.uses(json!({ "at": waits }));
            let (came, is_whole) = dropped::held(used, waits, ended).await;
            match came {
                Ok(said) => {
                    assert_eq!(said, json!([{ "at": waits }]));
                    done += 1;
                }
                Err(why) => {
                    let refusal = why.refusal();
                    let at = (is_there, waits);
                    assert_eq!(refusal.class, Class::Uncertain, "{at:?}: {refusal:?}");
                    unknown += 1;
                }
            }
            if is_whole {
                break;
            }
        }
        assert!(done > unknown && unknown > 0, "{done} and {unknown}");
        let mut calls = told.calls();
        let all = calls.len();
        calls.sort();
        calls.dedup();
        assert_eq!(calls.len(), all, "none was handed over twice");
    }
}

// --- How it is started ---

/// A server that turns its greeting away is not one that did for good: the
/// next that uses it has it started anew.
#[tokio::test]
async fn a_greeting_that_failed_is_not_kept() {
    let (home, told) = Home::with_server().await;
    home.uses(json!({})).await.unwrap();
    let (process, _) = home.backends.running().remove(0);
    home.backends.has(&process, vec![Does::Dies]);
    for (greets, why) in [
        (Greets::Badly, "tool_server_not_greeted"),
        (Greets::Much, "tool_server_answer_too_long"),
    ] {
        told.greets_with(greets);
        let no = home.uses(json!({})).await.unwrap_err();
        assert_eq!(refused(&no), (Class::Unavailable, why));
        assert_eq!(home.stands().await.0, "ended");
        // So many of its processes ended badly by now that the next waits.
        home.clock.advance_ms(60_000);
    }
    told.greets_with(Greets::Well);
    assert_eq!(
        home.uses(json!({ "a": 1 })).await.unwrap(),
        json!([{ "a": 1 }])
    );
}

/// Whoever waits for a start has it made again where it ended by no fault of the
/// program's before that was greeted, up to three times, and is told then that it
/// stopped. A use of a program that was changed is not made of what it is since,
/// and nothing is started more often for it, also where the program ends by itself
/// just then.
#[tokio::test]
async fn a_start_that_is_cut_short_is_made_so_often_and_no_more() {
    for (is_changed, exits) in [(false, false), (true, false), (true, true)] {
        let how = format!("changed: {is_changed}, exits: {exits}");
        let folder = Folder::new();
        let backends = FakeBackends::serve().await;
        let at = backends.address();
        let (home, told) = (Home::within(&folder, backends, at).await, Told::default());
        told.plays(&home);
        let made = home.signs_for(&server(), false).await;
        home.connects().await.unwrap();
        home.uses(json!({})).await.unwrap();
        // It ran well for long enough to be started again at once.
        home.clock.advance_ms(5 * 60_000);
        for (process, _) in home.backends.running() {
            home.backends.has(&process, vec![Does::Exits(0)]);
        }
        home.backends.until_running(0).await;

        told.greets_with(Greets::Never);
        let (before, mut seen) = (told.greeted(), made["created"]["revision"].clone());
        let mut greeted = before;
        let mut used = pin!(home.uses(json!({ "a": 1 })));
        let why = loop {
            tokio::select! {
                said = &mut used => break said.unwrap_err(),
                () = told.until(|told| told.greeted() > greeted) => {}
            }
            greeted = told.greeted();
            assert!(greeted <= before + 3, "{how}");
            if exits {
                for (process, _) in home.backends.running() {
                    home.backends.has(&process, vec![Does::Exits(0)]);
                }
            }
            if is_changed {
                let changed = json!({ "program": "tools", "seen": seen,
                    "command": "the-server", "folder": { "scratch": {} },
                    "environment": [{ "name": "TZ", "is": { "text": format!("UTC-{greeted}") } }] });
                seen = home.signs_for(&changed, true).await["updated"]["revision"].take();
            } else {
                home.backends.starts_again();
            }
        };
        let (times, why) = (told.greeted() - before, refused(&why).1);
        if is_changed {
            let whys = ["tool_changed", "tool_server_program_ended"];
            assert!(whys[..=usize::from(exits)].contains(&why), "{how}: {why}");
        } else {
            assert_eq!((times, why), (3, "tool_server_program_ended"), "{how}");
        }
    }
}

/// So does an asking whose start is cut short later: the program had answered its
/// greeting, and was changed as it was told that it may begin. Whoever asks the
/// server as it is since is handed nothing of what is over.
#[tokio::test]
async fn a_change_as_the_program_is_told_to_begin_costs_nobody_after_it() {
    let folder = Folder::new();
    let backends = FakeBackends::serve().await;
    let at = backends.address();
    let (home, told) = (Home::within(&folder, backends, at).await, Told::default());
    told.plays(&home);
    told.greets_with(Greets::Never);
    let made = home.signs_for(&server(), false).await;
    home.connects().await.unwrap();
    let mut first = pin!(home.checks());
    tokio::select! {
        said = &mut first => panic!("{said:?}"),
        () = told.until(|told| told.greeted() == 1) => {}
    }
    home.backends.holds(Operation::Send);
    let process = home.backends.running().remove(0).0;
    home.backends.has(&process, vec![told.greets_at_last()]);
    home.backends.until_heard(Operation::Send).await;
    let changed = json!({ "program": "tools", "seen": made["created"]["revision"],
        "command": "the-server", "folder": { "scratch": {} },
        "environment": [{ "name": "TZ", "is": { "text": "UTC" } }] });
    home.signs_for(&changed, true).await;
    told.greets_with(Greets::Well);
    // The changed program is started though nobody heard yet what the one before
    // was told.
    let is_started = async {
        while home.backends.running().iter().all(|it| it.0 == process) {
            tokio::time::sleep(std::time::Duration::from_millis(5)).await;
        }
        home.backends.lets_go(Operation::Send);
        std::future::pending::<()>().await;
    };
    let later = tokio::select! {
        said = home.checks() => said.unwrap(),
        () = is_started => unreachable!("it only waits"),
        () = tokio::time::sleep(std::time::Duration::from_secs(12)) => panic!("{:?}", told.methods()),
    };
    assert_eq!(later["checked"]["state"], "connected", "{later:?}");
    assert_eq!(refused(&first.await.unwrap_err()).1, "server_changed");
}

/// A program that answers its greeting and ends by itself before it was told that
/// it may begin is not started again for that use.
#[tokio::test]
async fn a_program_that_ends_before_it_may_begin_is_not_started_again() {
    for exit in [0, 1] {
        let (home, told) = Home::with_server().await;
        home.uses(json!({})).await.unwrap();
        let before = told.greeted();
        home.backends.starts_again();
        told.greets_with(Greets::Never);
        let mut used = pin!(home.uses(json!({ "a": 1 })));
        tokio::select! {
            said = &mut used => panic!("{said:?}"),
            () = told.until(|told| told.greeted() > before) => {}
        }
        let process = home.backends.running().remove(0).0;
        let ends = vec![told.greets_at_last(), Does::Exits(exit)];
        home.backends.has(&process, ends);
        told.greets_with(Greets::Well);
        let why = used.await.unwrap_err();
        assert_eq!(refused(&why).1, "tool_server_program_ended", "{exit}");
        assert_eq!(told.greeted() - before, 1, "{exit}");
    }
}

/// Nor is one that ended by itself before the service had said that it runs,
/// whoever asks: it is told of after one start, and by no word of how often it
/// ended before.
#[tokio::test]
async fn a_program_that_ends_as_it_is_opened_is_started_once() {
    for exit in [0, 1] {
        for is_used in [true, false] {
            let how = format!("exit {exit}, used: {is_used}");
            let (home, starts) = (Home::open().await, Arc::new(Mutex::new(0)));
            let plays = |home: &Home| {
                let starts = starts.clone();
                home.backends.plays("the-server", move || {
                    let starts = starts.clone();
                    move |heard: Heard<'_>| match heard {
                        Heard::Started(_) => {
                            *starts.lock().unwrap() += 1;
                            vec![Does::Exits(exit)]
                        }
                        _ => Vec::new(),
                    }
                });
            };
            if is_used {
                Told::default().plays(&home);
            } else {
                plays(&home);
            }
            home.creates(&server()).await.unwrap();
            home.connects().await.unwrap();
            if is_used {
                home.uses(json!({})).await.unwrap();
                home.backends.starts_again();
                plays(&home);
                let why = home.uses(json!({ "a": 1 })).await.unwrap_err();
                assert_eq!(refused(&why).1, "tool_server_program_ended", "{how}");
            } else {
                let said = home.checks().await.unwrap();
                assert_eq!(said["checked"]["state"], "failing", "{how}");
            }
            assert_eq!(*starts.lock().unwrap(), 1, "{how}");
        }
    }
}

/// However long a program takes to start, a call waits for it no longer than
/// it waits for anything, and the next finds it as far as it came: it is
/// started once, and greeted once.
#[tokio::test(start_paused = true)]
async fn a_program_that_starts_slowly_keeps_no_call_and_is_started_once() {
    let (home, told) = Home::with_server().await;
    let _speaks = home.speaks();
    home.uses(json!({})).await.unwrap();
    // It is slow to run, or runs and is slow to answer.
    for (runs, answers) in [(false, true), (true, false)] {
        let before = told.greeted();
        for (process, _) in home.backends.running() {
            home.backends.has(&process, vec![Does::Dies]);
        }
        // What it ended by before holds nothing up.
        home.clock.advance_ms(15 * 60_000);
        home.backends.until_running(0).await;
        if !runs {
            home.backends.holds(Operation::Open);
        }
        if !answers {
            told.greets_with(Greets::Never);
        }
        for _ in 0..2 {
            let since = tokio::time::Instant::now();
            let no = home.uses(json!({ "a": 1 })).await.unwrap_err();
            assert_eq!(
                refused(&no),
                (Class::Timeout, "tool_server_program_starting")
            );
            assert!(since.elapsed() <= std::time::Duration::from_secs(111));
        }
        if runs {
            // It answers what it was asked at first.
            let (process, _) = home.backends.running().remove(0);
            home.backends.has(&process, vec![told.greets_at_last()]);
        } else {
            home.backends.lets_go(Operation::Open);
        }
        told.greets_with(Greets::Well);
        assert_eq!(
            home.uses(json!({ "a": 1 })).await.unwrap(),
            json!([{ "a": 1 }])
        );
        assert_eq!(told.greeted(), before + 1);
        assert_eq!(home.backends.running().len(), 1);
    }
}

/// A start that everybody stopped waiting for is over in its time, with
/// nobody there to see it.
#[tokio::test(start_paused = true)]
async fn a_start_nobody_waits_for_is_given_up() {
    let (home, told) = Home::with_server().await;
    let _speaks = home.speaks();
    told.greets_with(Greets::Never);
    let no = home.uses(json!({})).await.unwrap_err();
    assert_eq!(refused(&no).1, "tool_server_failing");
    // Its person is told that it starts, and not that it does not run.
    let said = home.checks().await.unwrap();
    assert_eq!(
        said["checked"],
        json!({ "server": "mine", "state": "failing", "reason": "starting" })
    );
    let minutes = |n: u64| tokio::time::sleep(std::time::Duration::from_secs(60 * n));
    minutes(4).await;
    assert_eq!(home.stands().await.0, "open");
    minutes(2).await;
    assert_eq!(home.stands().await.0, "ended");
    home.backends.until_running(0).await;
    // It is started once more as it is asked. That it starts is no news of it
    // any more: it does not run, until it has answered.
    let said = home.checks().await.unwrap();
    assert_eq!(said["checked"]["reason"], "program");
    told.greets_with(Greets::Well);
    for (process, _) in home.backends.running() {
        home.backends.has(&process, vec![told.greets_at_last()]);
    }
    let said = home.checks().await.unwrap();
    assert_eq!(said["checked"]["state"], "connected");
}

/// A program that never answers is given up between two times the home asks it
/// by itself. It is said not to run from then on, though nobody asked again.
#[tokio::test(start_paused = true)]
async fn a_program_that_is_given_up_between_two_asks_does_not_go_on_starting() {
    let (home, told) = Home::with_server().await;
    let _speaks = home.speaks();
    told.greets_with(Greets::Never);
    home.asks_by_itself().await;
    let mine = home.as_listed().await;
    assert_eq!(
        (&mine["state"], &mine["reason"]),
        (&json!("failing"), &json!("starting"))
    );
    // It is asked at 30, 90 and 210 seconds, and then at 450.
    for _ in 0..20 {
        home.clock.advance_ms(15_000);
        tokio::time::sleep(std::time::Duration::from_secs(15)).await;
        home.asks_by_itself().await;
    }
    assert_eq!(told.greeted(), 1);
    assert_eq!(home.stands().await.0, "ended");
    assert_eq!(home.as_listed().await["reason"], "program");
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
