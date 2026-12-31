// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a program that is a server declares is of that program as it is
//! defined: once it is another, nothing it said before is used, and it is
//! asked again.

use opus::testkit::locus::backends::{Code, Operation};

use super::*;
use crate::support::settles;

/// `server` as it is made anew, with `command`.
fn with_command(command: &str) -> Value {
    let mut program = server();
    program["command"] = command.into();
    program
}

impl Home {
    /// Asks every server that is due what it offers.
    async fn asks_what_is_due(&self) {
        self.opus.start();
        let (cancel, rounds) = self.tasks.take("opus.tool_servers").unwrap();
        cancel.cancel();
        rounds.await;
        self.tasks.settle().await;
    }

    /// Has the program be as `program` says, from its revision `seen`.
    async fn redefines(&self, seen: u64, program: &Value) {
        let mut changed = program.clone();
        changed.as_object_mut().unwrap().remove("way");
        changed["seen"] = seen.into();
        self.update(raw(&changed)).await.unwrap();
    }

    async fn made_again(&self, program: &Value) {
        self.deletes("tools").await.unwrap();
        self.creates(program).await.unwrap();
    }

    async fn asks_of_mine(&self, args: &Value) -> Result<Value, GateRejection> {
        let first = self.opus.clone();
        let answered = self.sanctum.gate().answer::<ToolserverList>(
            &self.who,
            raw(args),
            |call| Box::pin(async move { ToolserverHandlers::list(&*first, call).await }),
            sanctum::unrepeatable,
        );
        Ok(read(answered.await?.get()))
    }

    /// Which declaration its tool is of, if it offers it.
    async fn declares(&self) -> Option<String> {
        let one = json!({ "server": "mine", "tool": "echo" });
        let listed = self.asks_of_mine(&json!({ "server": "mine" })).await;
        let offers = listed.unwrap()["tools"]["tools"].as_array().unwrap().len();
        let one = self.asks_of_mine(&one).await;
        assert_eq!(offers, usize::from(one.is_ok()));
        Some(one.ok()?["tool"]["declared"].as_str().unwrap().to_owned())
    }

    /// Uses its tool as somebody allowed it, by that declaration.
    async fn uses_as(&self, declared: &str) -> Result<Value, GateRejection> {
        self.uses_by(&self.who, declared).await
    }

    async fn uses_by(&self, who: &Caller, declared: &str) -> Result<Value, GateRejection> {
        let first = self.opus.clone();
        let args = json!({
            "server": "mine", "tool": "echo", "arguments": {}, "declared": declared
        });
        let answered = self.sanctum.gate().answer::<ToolserverCall>(
            who,
            raw(&args),
            |call| Box::pin(async move { ToolserverHandlers::call(&*first, call).await }),
            sanctum::unrepeatable,
        );
        Ok(read(answered.await?.get()))
    }

    /// How the server stands, and how many tools it is said to offer.
    async fn mine(&self) -> (String, u64) {
        let stands = self.server_stands().await;
        let state = stands["state"].as_str().unwrap().to_owned();
        (state, stands["tools"].as_u64().unwrap())
    }

    /// One whose program said what it offers, and which declaration it is.
    async fn that_declares() -> (Self, Told, String) {
        let (home, told) = Self::with_server().await;
        home.asks_what_is_due().await;
        assert_eq!(home.mine().await, ("connected".to_owned(), 1));
        let declared = home.declares().await.unwrap();
        (home, told, declared)
    }

    /// The program is another now, and has the same tool.
    async fn becomes_another(&self, how: Another) {
        match how {
            Another::Definition => {
                let mut program = server();
                program["hosts"] = json!(["api.example.com"]);
                self.redefines(1, &program).await;
            }
            Another::Program => self.made_again(&server()).await,
        }
    }
}

#[derive(Clone, Copy)]
enum Another {
    Definition,
    Program,
}

const ANOTHER: [Another; 2] = [Another::Definition, Another::Program];

/// Whoever allowed a tool allowed that of the program as it was then. Once
/// it is defined otherwise, or is another of the same name, it offers
/// nothing until it has said what, and that is another tool.
#[tokio::test]
async fn a_tool_that_was_allowed_is_of_one_definition_of_one_program() {
    for how in ANOTHER {
        let (home, told, allowed) = Home::that_declares().await;
        home.uses_as(&allowed).await.unwrap();
        let before = told.methods().len();
        home.becomes_another(how).await;
        assert_eq!(home.mine().await, ("unasked".to_owned(), 0));
        assert_eq!(home.declares().await, None);
        let no = home.uses_as(&allowed).await.unwrap_err();
        assert_eq!(refused(&no), (Class::Stale, "tool_changed"));
        // It was asked for whoever came, and given nothing to do.
        assert_eq!(told.methods().split_off(before), GREETED);
        let declared = home.declares().await.unwrap();
        assert_ne!(declared, allowed);
        home.uses_as(&declared).await.unwrap();
    }
}

/// Nobody need come for it to be asked again. One that is gone is said to
/// be.
#[tokio::test]
async fn a_program_that_is_another_is_asked_again_by_itself() {
    for how in ANOTHER {
        let (home, told, _) = Home::that_declares().await;
        let before = told.methods().len();
        home.becomes_another(how).await;
        home.asks_what_is_due().await;
        assert_eq!(told.methods().split_off(before), GREETED);
        assert_eq!(home.mine().await, ("connected".to_owned(), 1));
    }
    let (home, _told, _) = Home::that_declares().await;
    home.deletes("tools").await.unwrap();
    assert_eq!(home.mine().await, ("unasked".to_owned(), 0));
    home.asks_what_is_due().await;
    assert_eq!(home.mine().await, ("failing".to_owned(), 0));
    // There is one of the name again, and it is asked at once.
    home.creates(&server()).await.unwrap();
    home.asks_what_is_due().await;
    assert_eq!(home.mine().await, ("connected".to_owned(), 1));
}

/// An update that leaves the definition as it was changes nothing of what a
/// person allowed.
#[tokio::test]
async fn a_program_that_is_defined_as_it_was_is_asked_nothing_anew() {
    let (home, told, allowed) = Home::that_declares().await;
    let before = told.methods().len();
    home.redefines(1, &server()).await;
    home.asks_what_is_due().await;
    assert_eq!(told.methods().len(), before);
    assert_eq!(home.mine().await, ("connected".to_owned(), 1));
    assert_eq!(home.declares().await.as_ref(), Some(&allowed));
    home.uses_as(&allowed).await.unwrap();
}

/// What a program did before it was another is not what the other does: one
/// that does not answer offers nothing of it.
#[tokio::test]
async fn a_program_that_is_another_and_does_not_answer_offers_nothing() {
    let (home, _told, _) = Home::that_declares().await;
    home.backends
        .plays("a-dead-one", || |_: Heard<'_>| vec![Does::Exits(1)]);
    home.redefines(1, &with_command("a-dead-one")).await;
    home.asks_what_is_due().await;
    assert_eq!(home.mine().await, ("failing".to_owned(), 0));
    assert_eq!(home.declares().await, None);
}

/// A program is changed while it is asked what it offers. What came of that
/// asking is of the program before, and is not kept as the one there is
/// now, though it were defined as the one before is.
#[tokio::test]
async fn what_comes_of_an_asking_is_not_kept_of_a_program_changed_meanwhile() {
    for next in ["the-server", "a-slow-one"] {
        let (home, told) = (Home::open().await, Told::default());
        told.plays(&home);
        let heard = Told::default();
        let hears = heard.clone();
        home.backends.plays("a-slow-one", move || {
            let hears = hears.clone();
            move |it: Heard<'_>| {
                let Heard::Line(line) = it else {
                    return Vec::new();
                };
                let said = read(line);
                hears.0.lock().unwrap().push(said.clone());
                let greeted = json!({
                    "jsonrpc": "2.0", "id": said["id"],
                    "result": { "capabilities": { "tools": {} } }
                });
                match said["method"].as_str() {
                    Some("initialize") => vec![Does::line(&greeted.to_string())],
                    _ => Vec::new(),
                }
            }
        });
        home.creates(&with_command("a-slow-one")).await.unwrap();
        home.connects().await.unwrap();
        let mut asking = Box::pin(home.asks_what_is_due());
        let asked = async {
            while heard.methods() != GREETED {
                tokio::task::yield_now().await;
            }
        };
        tokio::select! {
            biased;
            () = &mut asking => panic!("it was not asked"),
            () = asked => {}
        }
        home.redefines(1, &with_command(next)).await;
        asking.await;
        assert_eq!(home.mine().await, ("unasked".to_owned(), 0));
        if next == "the-server" {
            home.asks_what_is_due().await;
            assert_eq!(home.mine().await, ("connected".to_owned(), 1));
        }
    }
}

/// A yes to one use is used by the use that is handed to the program. None is
/// while the program does not start, and one that stopped before it was handed
/// anything is started again on the same yes.
#[tokio::test]
async fn a_yes_to_one_use_waits_for_the_program_to_take_it() {
    // One whose Gate asks its person.
    let (home, told) = (Home::live().await, Told::default());
    told.plays(&home);
    home.signs_for(&server(), false).await;
    home.connects().await.unwrap();
    home.asks_what_is_due().await;
    let declared = home.declares().await.unwrap();
    let turn = Caller::Turn(home.turn(1, 1));
    let asked = |came: Result<Value, GateRejection>| {
        let card = came.unwrap()["asked"]["card"].clone();
        serde_json::from_value::<prima::CardId>(card).expect("its person is asked")
    };
    let uses = || {
        told.methods()
            .iter()
            .filter(|it| *it == "tools/call")
            .count()
    };
    let card = asked(home.uses_by(&turn, &declared).await);
    settles(&home.sanctum, &home.who, card, "allow_once").await;
    home.uses(json!({ "do": "leave" })).await.unwrap();
    told.greets_with(Greets::Badly);
    home.uses_by(&turn, &declared).await.unwrap_err();
    assert_eq!(uses(), 1);
    told.greets_with(Greets::Well);
    let done = home.uses_by(&turn, &declared).await.unwrap();
    assert!(done.get("returned").is_some(), "{done}");
    assert_eq!(uses(), 2);
    let another = asked(home.uses_by(&turn, &declared).await);
    assert_ne!(another, card);
    assert_eq!(uses(), 2);

    // It ends in the very moment the use is handed to it, which used the yes
    // by then and was not taken. The next start is given it.
    settles(&home.sanctum, &home.who, another, "allow_once").await;
    home.backends.passes(Operation::Send);
    home.backends.refuses(Operation::Send, Code::LifetimeOver);
    let done = home.uses_by(&turn, &declared).await.unwrap();
    assert!(done.get("returned").is_some(), "{done}");
    assert_eq!(uses(), 3);
    asked(home.uses_by(&turn, &declared).await);
}
