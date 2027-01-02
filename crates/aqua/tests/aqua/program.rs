// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A program that thinks for a turn: one of its person's own, in a session
//! of its own, told the question and what its calls came to.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use aqua::ops::thread::Unanswered;
use aqua::ops::{CrewHandlers, CrewInspect, CrewInspectAnswer, CrewSet, CrewSetAnswer};
use aqua::ports::Capture;
use aqua::testkit::FIRST;
use compendium::testkit::{self, Shelf};
use opus::ops::{ProgramCreate, ProgramHandlers, ProgramInstall};
use opus::testkit::locus::backends::{Code, Does, FakeBackends, Operation};
use opus::testkit::programs::brain::FakeBrain;
use prima::digest::Digest;
use prima::task::{BoxFuture, Exit, Token, Work};
use prima::{ScopeId, ScopeSet, SharedThreadId};
use sanctum::authority::StandingKind;
use sanctum::testing::{self, athanor_of, person};
use serde_json::{Value, json};

use super::assistant::hears;
use super::turns::{
    Home, home_with_programs, last_change, lines, me, raw, turn, turns_of, unanswered,
};

const COMMAND: &str = "cyfr-claude-code";

fn permission() -> Value {
    json!({ "t": "question", "question": "q", "kind": "permission", "text": "Private command",
        "decline": false, "about": { "name": "Private tool", "kind": "run" }, "options": [
            { "id": "approve", "label": "Approve", "is": "allow_once" },
            { "id": "reject", "label": "Reject", "is": "reject_once" },
            { "id": "block", "label": "Always reject", "is": "reject_always" },
        ] })
}

/// What `turn` did, as it is remembered.
async fn did(home: &Home, turn: prima::TurnId) -> String {
    let captured = home.sanctum.store().write(arca::Lane::Normal, move |tx| {
        let grant = arca::testkit::athanor(tx, athanor_of(me()));
        Capture::turn(tx, &grant, turn)
    });
    captured.await.unwrap().unwrap().text
}

/// A home whose person's Aqua thinks with a program of theirs, which
/// answers what it is told as `script` says, and the service it runs at.
pub(super) async fn thinking(
    script: impl Fn(&Value) -> Option<Vec<Value>> + Send + Sync + 'static,
) -> (Home, FakeBrain, FakeBackends) {
    let backends = FakeBackends::serve().await;
    let home = home_with_programs(backends.address());
    let program = FakeBrain::scripted(&backends, COMMAND, script);
    let thinker = json!({
        "program": "thinker", "way": "brain", "command": COMMAND,
        "folder": { "kept": { "megabytes": 64 } },
    });
    has_program(&home, &thinker, "p1").await;
    thinks_with(&home, "thinker", "c1").await;
    (home, program, backends)
}

/// `me` has the program `made` says.
async fn has_program(home: &Home, made: &Value, key: &str) {
    let (caller, opus) = (person(me()), home.opus.clone());
    let made = home.sanctum.gate().answer::<ProgramCreate>(
        &caller,
        raw(made, key),
        |call| Box::pin(async move { ProgramHandlers::create(&*opus, call).await }),
        sanctum::unrepeatable,
    );
    made.await.unwrap();
}

/// `me` has another program beside that, which they call `second`.
async fn has_second(home: &Home) {
    let second = json!({
        "program": "second", "way": "brain", "command": COMMAND,
        "folder": { "kept": { "megabytes": 64 } },
    });
    has_program(home, &second, "p2").await;
}

/// Whoever `me`'s Aqua is thinks with the program they call `name`.
async fn thinks_with(home: &Home, name: &str, key: &str) {
    let caller = person(me());
    let look = raw(&json!({ "name": FIRST }), &format!("look-{key}"));
    let look = home.sanctum.gate().admit::<CrewInspect>(&caller, look);
    let CrewInspectAnswer::Crew { crew } = CrewHandlers::inspect(&*home.aqua, look.await.unwrap())
        .await
        .unwrap();
    let brain = json!({ "program": { "name": name } });
    let with = json!({ "name": FIRST, "title": "First", "seen": crew.revision, "brain": brain });
    let call = home
        .sanctum
        .gate()
        .admit::<CrewSet>(&caller, raw(&with, key));
    let set = CrewHandlers::set(&*home.aqua, call.await.unwrap()).await;
    assert!(matches!(set, Ok(CrewSetAnswer::Set { .. })));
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
            .contains("You are “First”, this person's Aqua.")
    );
    let tools = started[0]["tools"].as_array().unwrap();
    let named: Vec<_> = tools
        .iter()
        .map(|it| it["name"].as_str().unwrap())
        .collect();
    assert!(
        named.contains(&"note-add") && named.contains(&"put_tiles"),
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
async fn program_permission_is_denied_once_and_the_turn_can_finish() {
    for (offers_rejection, takes_reply, status) in [
        (true, true, "Answered"),
        (true, false, "Failed"),
        (false, false, "Failed"),
    ] {
        let post = Mutex::new(Value::Null);
        let (home, program, _service) = thinking(move |told| {
            let accepted = json!({ "t": "accepted", "id": told["id"] });
            Some(match told["t"].as_str()? {
                "post" => {
                    *post.lock().unwrap() = told["id"].clone();
                    let mut question = permission();
                    if !offers_rejection {
                        question["options"].as_array_mut().unwrap().remove(1);
                    }
                    vec![accepted, question]
                }
                "reply" if takes_reply => vec![
                    accepted,
                    json!({ "t": "said", "message": "m1", "text": "I can continue without it." }),
                    json!({ "t": "idle", "answered": [post.lock().unwrap().clone()], "stop": "end_turn" }),
                ],
                "reply" => vec![FakeBrain::refuses(&told["id"], "skipped", "The reply was refused.")],
                _ => return None,
            })
        }).await;

        let thread = home.say("k1", "What can you do?").await;
        tokio::time::timeout(Duration::from_secs(5), home.carry())
            .await
            .expect("the program permission must not leave the turn waiting");
        assert_eq!(last(&home, thread).await, status);
        if !takes_reply {
            let why = unanswered(&home, thread).await;
            assert_eq!(why, Some(Unanswered::ProgramDenied));
        }
        let read = home.read(me(), thread).await;
        assert!(
            read.iter().any(
                |(_, text)| text == "aqua: CYFR denied the program’s request to run a command."
            )
        );
        assert!(!read.iter().any(|(_, text)| text.contains("Private")));
        let replies = program.heard("reply");
        if offers_rejection {
            let [reply] = replies.as_slice() else {
                panic!("the question was answered once")
            };
            assert_eq!(reply["question"], "q");
            assert_eq!(reply["outcome"], "chosen");
            assert_eq!(reply["choice"], "reject");
        } else {
            assert!(replies.is_empty());
        }
    }
}

/// Nobody fills in a form of a program's, whatever it asks for. It is told no,
/// and the turn goes on.
#[tokio::test]
async fn a_programs_form_is_declined_and_the_turn_can_finish() {
    let post = Mutex::new(Value::Null);
    let (home, program, _service) = thinking(move |told| {
        let accepted = json!({ "t": "accepted", "id": told["id"] });
        Some(match told["t"].as_str()? {
            "post" => {
                *post.lock().unwrap() = told["id"].clone();
                vec![accepted, json!({ "t": "question", "question": "q", "kind": "form", "text": "Private words", "decline": true })]
            }
            "reply" => vec![
                accepted,
                json!({ "t": "said", "message": "m1", "text": "I can continue without it." }),
                json!({ "t": "idle", "answered": [post.lock().unwrap().clone()], "stop": "end_turn" }),
            ],
            _ => return None,
        })
    })
    .await;
    let thread = home.say("k1", "Go on.").await;
    tokio::time::timeout(Duration::from_secs(5), home.carry())
        .await
        .expect("the form must not leave the turn waiting");
    assert_eq!(last(&home, thread).await, "Answered");
    let read = home.read(me(), thread).await;
    assert!(!read.iter().any(|(_, text)| text.contains("Private")));
    let replies = program.heard("reply");
    let [reply] = replies.as_slice() else {
        panic!("the form was answered once")
    };
    assert_eq!(reply["outcome"], "declined");
}

#[tokio::test]
async fn program_permission_withdrawal_does_not_fail_the_turn() {
    for before_reply in [true, false] {
        let post = Mutex::new(Value::Null);
        let (home, program, _service) = thinking(move |told| {
            let accepted = json!({ "t": "accepted", "id": told["id"] });
            let withdrawn = json!({ "t": "unasked", "question": "q" });
            let finished = || [
                json!({ "t": "said", "message": "m1", "text": "I can continue." }),
                json!({ "t": "idle", "answered": [post.lock().unwrap().clone()], "stop": "end_turn" }),
            ];
            Some(match told["t"].as_str()? {
                "post" => {
                    *post.lock().unwrap() = told["id"].clone();
                    if before_reply {
                        let mut lines = vec![permission(), withdrawn, accepted];
                        lines.extend(finished());
                        lines
                    } else {
                        vec![accepted, permission()]
                    }
                }
                "reply" => {
                    let mut lines = vec![withdrawn, FakeBrain::refuses(&told["id"], "skipped", "The question was withdrawn.")];
                    lines.extend(finished());
                    lines
                }
                _ => return None,
            })
        }).await;
        let thread = home.say("k1", "Go on.").await;
        tokio::time::timeout(Duration::from_secs(5), home.carry())
            .await
            .unwrap();
        assert_eq!(
            home.read(me(), thread).await,
            lines([
                (1, "person: Go on."),
                (3, "aqua: I can continue."),
                (4, "Answered")
            ])
        );
        assert_eq!(program.heard("reply").len(), usize::from(!before_reply));
    }
}

#[tokio::test]
async fn program_permission_notices_are_once_per_kind_across_a_turns_steps() {
    let post = Mutex::new(Value::Null);
    let (home, program, _service) = thinking(move |told| {
        let accepted = json!({ "t": "accepted", "id": told["id"] });
        let question = |id: &str, kind: &str| {
            let mut q = permission();
            q["question"] = json!(id);
            q["about"]["kind"] = json!(kind);
            q
        };
        Some(match told["t"].as_str()? {
            "post" => {
                *post.lock().unwrap() = told["id"].clone();
                vec![accepted, question("q1", "run")]
            }
            "answer" => vec![accepted, question("q3", "run")],
            "reply" => match told["question"].as_str()? {
                "q1" => vec![accepted, question("q2", "run")],
                "q2" => vec![
                    accepted,
                    json!({ "t": "ask", "ask": "k", "name": "note-list", "arguments": {} }),
                ],
                "q3" => vec![accepted, question("q4", "edit")],
                "q4" => vec![
                    accepted,
                    json!({ "t": "said", "message": "m1", "text": "I can continue." }),
                    json!({ "t": "idle", "answered": [post.lock().unwrap().clone()], "stop": "end_turn" }),
                ],
                _ => return None,
            },
            _ => return None,
        })
    }).await;
    home.tool_says(&json!({ "notes": { "notes": [] } }), ScopeSet::new());
    let thread = home.say("k1", "Go on.").await;
    tokio::time::timeout(Duration::from_secs(5), home.carry())
        .await
        .unwrap();
    assert_eq!(program.heard("reply").len(), 4);
    assert_eq!(program.heard("answer").len(), 1);
    let read = home.read(me(), thread).await;
    let notices: Vec<_> = read
        .iter()
        .filter_map(|(_, text)| {
            text.starts_with("aqua: CYFR denied")
                .then_some(text.as_str())
        })
        .collect();
    assert_eq!(
        notices,
        [
            "aqua: CYFR denied the program’s request to run a command.",
            "aqua: CYFR denied the program’s request to edit a file.",
        ]
    );
    assert_eq!(read.last().unwrap().1, "Answered");
}

#[tokio::test]
async fn program_permission_denial_has_one_reason() {
    for prompt in ["permission", "form", "uncarried"] {
        let (home, _, _service) = thinking(move |told| {
            let accepted = json!({ "t": "accepted", "id": told["id"] });
            Some(match told["t"].as_str()? {
                "post" if prompt == "uncarried" => {
                    vec![accepted, json!({ "t": "ending", "why": "asked" })]
                }
                "post" if prompt == "form" => vec![
                    accepted,
                    json!({
                        "t": "question", "question": "q", "kind": "form", "decline": true,
                    }),
                ],
                "post" => vec![accepted, permission()],
                "reply" => vec![
                    accepted,
                    json!({ "t": "idle", "answered": [], "stop": "cancelled" }),
                ],
                _ => return None,
            })
        })
        .await;
        let thread = home.say("k1", "Go on.").await;
        tokio::time::timeout(Duration::from_secs(5), home.carry())
            .await
            .unwrap();
        assert_eq!(last(&home, thread).await, "Failed");
        let why = unanswered(&home, thread).await;
        assert_eq!(why, Some(Unanswered::ProgramDenied));
    }
}

#[tokio::test]
async fn program_permission_stop_releases_each_exchange_wait() {
    for blocked in ["start", "work", "post", "answer", "reply"] {
        let (posted, seen) = tokio::sync::oneshot::channel();
        let posted = Mutex::new(Some(posted));
        let (home, _, _service) = thinking(move |told| {
            if told["t"] == blocked {
                posted.lock().unwrap().take().unwrap().send(()).unwrap();
                return Some(Vec::new());
            }
            if told["t"] == "post" {
                let accepted = json!({ "t": "accepted", "id": told["id"] });
                let next = if blocked == "reply" {
                    permission()
                } else {
                    json!({ "t": "ask", "ask": "k", "name": "note-list", "arguments": {} })
                };
                return Some(vec![accepted, next]);
            }
            None
        })
        .await;
        home.tool_says(&json!({ "notes": { "notes": [] } }), ScopeSet::new());
        let thread = home.say("k1", "Are you there?").await;
        let carried = tokio::spawn(home.carried().unwrap());
        tokio::time::timeout(Duration::from_secs(5), seen)
            .await
            .unwrap()
            .unwrap();
        home.stop(me(), thread).await.unwrap();
        let done = tokio::time::timeout(Duration::from_secs(5), carried)
            .await
            .unwrap_or_else(|_| panic!("Stop must release the turn while waiting for {blocked}"));
        assert_eq!(done.unwrap(), Exit::Done);
        assert_eq!(last(&home, thread).await, "Stopped");
    }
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

/// A home that stood still for a moment throws no message back where a program
/// thinks either: whichever transaction runs past its time, as the program is
/// opened, as it is asked and as it is told what it called, its person has their
/// answer, and it was asked and called once.
#[tokio::test]
async fn a_program_answers_whichever_transaction_of_its_turn_runs_over() {
    for others in 0.. {
        let (home, program, _service) = thinking(lists_notes()).await;
        home.tool_says(&json!({ "notes": { "notes": [] } }), ScopeSet::new());
        let thread = home.say("k1", "What do I know?").await;
        let store = home.sanctum.store();
        arca::testkit::runs_over(store, others);
        let carried = tokio::time::timeout(Duration::from_secs(20), home.carry()).await;
        let is_last = arca::testkit::none_ran_over(store);
        carried.unwrap_or_else(|_| panic!("the one after {others}"));
        let read = home.read(me(), thread).await;
        let said = [(3, "aqua: You have no notes."), (4, "Answered")];
        assert_eq!(read[1..], lines(said), "the one after {others}");
        // One that is made again is the same one to the Gate.
        let mut called = home.calls_made();
        called.dedup();
        assert_eq!(called.len(), 1, "the one after {others}: {called:?}");
        assert_eq!(program.heard("post").len(), 1, "the one after {others}");
        if is_last {
            assert!(others > 10, "{others}");
            break;
        }
    }
}

/// How a test has the driver go on from here.
#[derive(Default)]
struct Driven {
    /// The post its process was last given.
    post: Value,
    /// Whether its process made a call it is not told of yet.
    waits: bool,
}

/// A driver as the real ones are: it takes an answer only to a call its own
/// process waits for. Asked something, it lists the notes first. Told in
/// words what its calls came to, it answers.
fn lists_notes() -> impl Fn(&Value) -> Option<Vec<Value>> + Send + Sync + 'static {
    let driven = Mutex::new(Driven::default());
    move |told| {
        let mut driven = driven.lock().unwrap();
        let accepted = json!({ "t": "accepted", "id": told["id"] });
        let answers = |post: &Value| {
            vec![
                json!({ "t": "said", "message": "m1", "text": "You have no notes." }),
                json!({ "t": "idle", "answered": [post], "stop": "end_turn" }),
            ]
        };
        match told["t"].as_str() {
            Some("start") => {
                driven.waits = false;
                None
            }
            Some("post") => {
                driven.post = told["id"].clone();
                let text = told["content"][0]["text"].as_str().unwrap_or_default();
                if text.starts_with("What the calls you made came to") {
                    let mut lines = vec![accepted];
                    lines.extend(answers(&told["id"]));
                    return Some(lines);
                }
                driven.waits = true;
                let asks = json!({ "t": "ask", "ask": "k1", "name": "note-list", "arguments": {} });
                Some(vec![accepted, asks])
            }
            Some("answer") if !driven.waits => Some(vec![FakeBrain::refuses(
                &told["id"],
                "skipped",
                "Claude Code holds no call of that id.",
            )]),
            Some("answer") => {
                driven.waits = false;
                let mut lines = vec![accepted];
                lines.extend(answers(&driven.post));
                Some(lines)
            }
            _ => None,
        }
    }
}

/// What `me` reads last in `thread`.
async fn last(home: &Home, thread: prima::ThreadId) -> String {
    home.read(me(), thread).await.pop().unwrap().1
}

/// A program that cannot answer says why in its driver's own closed words,
/// and its person is told that, and nothing the program wrote.
#[tokio::test]
async fn a_program_that_cannot_answer_says_whether_it_is_to_be_installed_or_signed_in() {
    // One it is to take later is given to it again once its turn is over.
    let refused = |told: &Value, how: &str, is: &str, again: bool| {
        if how.starts_with("later ") && !again {
            return vec![
                json!({ "t": "later", "id": told["id"] }),
                json!({ "t": "idle", "answered": [], "stop": "end_turn" }),
            ];
        }
        let mut refused = FakeBrain::refuses(&told["id"], "not done", "sk-secret");
        refused[how.trim_start_matches("later ")] = is.into();
        vec![refused]
    };
    let failed = |told: &Value, kind: &str| {
        let id = &told["id"];
        vec![
            json!({ "t": "accepted", "id": id }),
            json!({ "t": "error", "type": kind, "message": "sk-secret" }),
            json!({ "t": "idle", "answered": [id], "stop": "error" }),
        ]
    };
    for (how, is, why) in [
        ("program", "missing", Unanswered::ProgramNotReady),
        ("account", "signed_out", Unanswered::ProgramSignedOut),
        // It may have it, whether that is said at once or later.
        ("why", "uncertain", Unanswered::ProgramUnsure),
        ("later why", "uncertain", Unanswered::ProgramUnsure),
        ("", "authentication", Unanswered::ProgramSignedOut),
        ("", "usage_limited", Unanswered::ToldToWait),
        ("", "unknown_model", Unanswered::ModelUnknown),
        ("", "provider_error", Unanswered::ProgramFailed),
    ] {
        let posted = AtomicBool::new(false);
        let script = move |told: &Value| {
            (told["t"] == "post").then(|| match how {
                "" => failed(told, is),
                how => refused(told, how, is, posted.swap(true, Ordering::Relaxed)),
            })
        };
        let (home, _, _service) = thinking(script).await;
        let thread = home.say("k1", "Hello.").await;
        home.carry().await;
        assert_eq!(last(&home, thread).await, "Failed", "{how} {is}");
        let turn = last_change(&home, thread).await;
        assert_eq!(turn.why, Some(why), "{how} {is}");
        // The home knows no more of it than the reason says.
        assert_eq!(turn.says, None, "{how} {is}");
    }
}

/// A driver looks at its program before it asks it anything. One that is not
/// there or too old ends there, and is no program that broke down. One whose folder is full
/// is not opened at all.
#[tokio::test]
async fn a_program_that_does_not_start_says_what_would_have_it_start() {
    for ends in ["outdated", "unrunnable"] {
        let ending = move |told: &Value| {
            (told["t"] == "start").then(|| vec![json!({ "t": "ending", "why": ends })])
        };
        let (home, program, _service) = thinking(ending).await;
        let thread = home.say("k1", "Hello.").await;
        home.carry().await;
        let why = unanswered(&home, thread).await;
        assert_eq!(why, Some(Unanswered::ProgramNotReady), "{ends}");
        assert!(program.heard("post").is_empty());
    }

    // What no reason names is told in the home's own sentence for it.
    let ending = |told: &Value| {
        (told["t"] == "start").then(|| vec![json!({ "t": "ending", "why": "unsupported" })])
    };
    let (home, _, _service) = thinking(ending).await;
    let thread = home.say("k1", "Hello.").await;
    home.carry().await;
    let turn = last_change(&home, thread).await;
    assert_eq!(turn.why, Some(Unanswered::ProgramFailed));
    let says = "The program can't be used the way it is installed.";
    assert_eq!(turn.says.as_deref(), Some(says));

    let (home, _, service) = thinking(|_| None).await;
    service.refuses(Operation::Open, Code::HomeOverCap);
    let thread = home.say("k1", "Hello.").await;
    home.carry().await;
    let why = unanswered(&home, thread).await;
    assert_eq!(why, Some(Unanswered::FolderFull));
}

/// Who writes while their program is being installed is told that, and which it is:
/// it did not fail. What they write once it is there it answers.
#[tokio::test]
async fn a_program_that_is_being_installed_is_said_to_be_by_its_name() {
    let (home, program, service) = thinking(|told| (told["t"] == "update").then(Vec::new)).await;
    home.opus.start();
    let installs = {
        let (gate, opus) = (home.sanctum.clone(), home.opus.clone());
        tokio::spawn(async move {
            let (caller, install) = (person(me()), json!({ "program": "thinker", "seen": 1 }));
            let answered = gate.gate().answer::<ProgramInstall>(
                &caller,
                raw(&install, "i1"),
                |call| Box::pin(async move { ProgramHandlers::install(&*opus, call).await }),
                sanctum::unrepeatable,
            );
            answered.await.map(drop)
        })
    };
    program.until_heard("update").await;
    let thread = home.say("k1", "Hello.").await;
    home.carry().await;
    let turn = last_change(&home, thread).await;
    assert_eq!(turn.why, Some(Unanswered::ProgramInstalling));
    assert_eq!(turn.program.as_deref(), Some("thinker"));

    let asked = program.heard("update")[0]["id"].clone();
    let done = json!({ "t": "updated", "id": asked, "change": "installed", "after": "1.3.0" });
    let (session, _) = service.running().remove(0);
    service.has(&session, vec![Does::line(&done.to_string())]);
    installs.await.unwrap().unwrap();
    home.say("k2", "Again.").await;
    home.carry().await;
    let turn = last_change(&home, thread).await;
    assert_eq!((turn.why, turn.program), (None, None));
    assert_eq!(last(&home, thread).await, "Answered");
}

/// One that is taken away leaves an Aqua that has nothing to think with.
#[tokio::test]
async fn a_program_that_is_not_there_is_said_to_be_missing() {
    let (home, _, _service) = thinking(|_| None).await;
    let with = json!({ "name": FIRST, "title": "First", "seen": 2, "brain": { "program": { "name": "another" } } });
    let caller = person(me());
    let call = home.sanctum.gate();
    let call = call.admit::<CrewSet>(&caller, raw(&with, "c2")).await;
    CrewHandlers::set(&*home.aqua, call.unwrap()).await.unwrap();
    let thread = home.say("k1", "Hello.").await;
    home.carry().await;
    let why = unanswered(&home, thread).await;
    assert_eq!(why, Some(Unanswered::ProgramMissing));
}

fn card() -> prima::CardId {
    prima::CardId::mint(1, [5; 10])
}

/// `me` says yes on the card, and whoever asked hears of it.
async fn says_yes(home: &Home) {
    home.tool_says(&json!({ "notes": { "notes": [] } }), ScopeSet::new());
    testing::settle(&home.sanctum, me(), card(), true).await;
    hears(home, "aqua.card").await;
}

/// The program's call waits at a card. Whoever carried the turn has left by
/// the time its person says yes, and the program's process with them: the
/// next is told in words what the call came to, and no answer to a call it
/// never made.
#[tokio::test]
async fn a_program_goes_on_once_its_person_said_yes_and_is_told_what_its_call_came_to() {
    let (home, program, _service) = thinking(lists_notes()).await;
    testing::resident(&home.sanctum, me()).await;
    home.tool_says(&super::assistant::asked_on(card()), ScopeSet::new());
    let thread = home.say("k1", "What do I know?").await;
    home.carry().await;
    assert_eq!(last(&home, thread).await, "Waiting");
    // That its session ended ends no turn that waits for its person.
    hears(&home, "aqua.work").await;
    assert_eq!(last(&home, thread).await, "Waiting");

    says_yes(&home).await;
    home.carry().await;
    assert_eq!(home.tools_asked(), ["note.list", "note.list"]);
    let read = home.read(me(), thread).await;
    let said: Vec<_> = read.iter().map(|(_, said)| said.as_str()).collect();
    assert_eq!(
        said[said.len() - 2..],
        ["aqua: You have no notes.", "Answered"]
    );
    assert!(program.heard("answer").is_empty());
    // The process that goes on with the session is named the post nobody
    // knows the first to have answered, and is posted the rest.
    let started = program.heard("start");
    assert_eq!(started.len(), 2);
    assert_eq!(started[1]["session"], "session-1");
    assert_eq!(started[1]["pending"].as_array().unwrap().len(), 1);
    let posts = program.heard("post");
    assert_eq!(posts.len(), 2);
    let came = posts[1]["content"][0]["text"].as_str().unwrap();
    assert!(came.contains("note-list (k1) came to:"), "{came}");
    assert!(came.contains(r#"{"notes":{"notes":[]}}"#), "{came}");
}

/// The program's call waits at a card as its person asks something else. It
/// goes on with its session for that, and is told that the call waits still.
/// Then it is told what came of it, in the same session.
#[tokio::test]
async fn a_program_is_told_what_waits_and_goes_on_with_its_session_for_what_is_asked_next() {
    let (home, program, _service) = thinking(listens()).await;
    testing::resident(&home.sanctum, me()).await;
    home.tool_says(&super::assistant::asked_on(card()), ScopeSet::new());
    let thread = home.say("k1", "What do I know?").await;
    home.carry().await;
    home.say("k2", "When does it open?").await;
    home.carry().await;
    assert_eq!(last(&home, thread).await, "Answered");
    let posts = program.heard("post");
    assert_eq!(texts(&posts[1]["content"]), ["When does it open?"]);
    let before = texts(&posts[1]["context"]);
    let [waits] = &before[..] else {
        panic!("{before:?}")
    };
    assert!(waits.starts_with("CYFR said:"), "{waits}");
    assert!(
        waits.ends_with(r#"{"asked":["What do I know?"],"waits":["Notes"]}"#),
        "{waits}"
    );

    says_yes(&home).await;
    home.carry().await;
    let read = home.read(me(), thread).await;
    let said: Vec<_> = read.iter().map(|(_, said)| said.as_str()).collect();
    assert_eq!(said[said.len() - 2..], ["aqua: You have none.", "Answered"]);
    assert!(!said.contains(&"Stopped"), "{said:?}");
    let started = program.heard("start");
    assert!(started[1..].iter().all(|it| it["session"] == "session-1"));
    let came = program.heard("post").pop().unwrap()["content"][0]["text"].clone();
    assert!(came.as_str().unwrap().contains("note-list (k1) came to:"));
}

/// What `blocks` say, without when each was sent.
pub(super) fn texts(blocks: &Value) -> Vec<String> {
    let blocks = blocks.as_array().cloned().unwrap_or_default();
    let texts = blocks.iter().map(|it| it["text"].as_str().unwrap());
    let texts = texts.filter(|it| !it.starts_with("Sent on "));
    let texts = texts.map(|it| it.split("\n\nSent on ").next().unwrap());
    texts.map(str::to_owned).collect()
}

/// A program that goes on with its session heard what was said to it and
/// what it answered. What was said while it was at work it did not.
#[tokio::test]
async fn a_program_is_told_what_was_said_since_it_last_spoke() {
    let (home, program, _service) = thinking(|_| None).await;
    home.say("k1", "One.").await;
    // While the first is answered:
    home.say("k2", "My sister is called Ada.").await;
    let thread = home.say("k3", "What is she called?").await;
    home.carry().await;
    assert_eq!(last(&home, thread).await, "Answered");
    let posts = program.heard("post");
    assert_eq!(posts.len(), 2);
    assert_eq!(texts(&posts[0]["context"]), Vec::<String>::new());
    assert_eq!(texts(&posts[1]["content"]), ["What is she called?"]);
    let before = ["Your person said:\nMy sister is called Ada."];
    assert_eq!(texts(&posts[1]["context"]), before);
}

/// What a chat asked behind a turn waited for its person's account once that
/// had ended, and what she asked after it was answered. The program is told the
/// chat's once: as what it is asked once it may be, or, where she stopped it,
/// before what she says next: also where her stop comes as its turn has just
/// begun and told it nothing yet.
#[tokio::test]
async fn a_program_is_told_once_what_waited_while_others_were_answered() {
    for stopped in ["never", "as it waits", "as it begins"] {
        let is_stopped = stopped != "never";
        let (home, program, _service) = thinking(|_| None).await;
        testing::resident(&home.sanctum, me()).await;
        let made = testing::Made {
            number: 1,
            kind: StandingKind::Channel,
            by_token: true,
            suspended: None,
            revoked: false,
        };
        let bot = prima::EntryId::mint(1, [1; 10]);
        let chat = testing::stands(&home.sanctum, me(), bot, made).await;
        let thread = home.say("k1", "Hi").await;
        let asks = json!({ "body": "Water the plants" });
        let chat = testing::channel(chat, me());
        home.send(&chat, "chat", asks).await.unwrap();
        testing::pauses_from_outside(&home.sanctum, me()).await;
        home.carry().await;
        assert!(home.begun().is_none());
        home.say("k2", "And tidy up").await;
        home.carry().await;
        if stopped != "as it waits" {
            testing::resumes(&home.sanctum, me()).await;
            hears(&home, "aqua.next").await;
        }
        if is_stopped {
            home.stop(me(), thread).await.unwrap();
            home.say("k3", "Go on").await;
        }
        home.carry().await;
        let posts = program.heard("post");
        assert_eq!(posts.len(), 3);
        let [context, content] = ["context", "content"].map(|it| texts(&posts[2][it]));
        let told: Vec<_> = context.iter().chain(&content).collect();
        let once = told.iter().filter(|it| it.contains("Water the plants"));
        assert_eq!(once.count(), 1, "{stopped}: {told:?}");
        let asked = if is_stopped {
            "Go on"
        } else {
            "Water the plants"
        };
        assert_eq!(content, [asked], "{told:?}");
    }
}

/// A driver whose program is slow to answer the first it is asked, and has
/// lost its session by the time it is started again.
fn forgets() -> impl Fn(&Value) -> Option<Vec<Value>> + Send + Sync + 'static {
    let posts = Mutex::new(0);
    move |told| match told["t"].as_str() {
        // Its session is gone: it is started on a new one.
        Some("start") if !told["session"].is_null() => Some(vec![json!({ "t": "gone" })]),
        Some("post") => {
            let mut posts = posts.lock().unwrap();
            *posts += 1;
            (*posts == 1).then(|| vec![json!({ "t": "accepted", "id": told["id"] })])
        }
        _ => None,
    }
}

/// Goes on with `carried` until the program was given `posts` posts.
pub(super) async fn until_posted(
    carried: &mut BoxFuture<'static, Exit>,
    program: &FakeBrain,
    posts: usize,
) {
    until_told(carried, program, ("post", posts)).await;
}

/// The same until it was told so many of what is called `name`.
async fn until_told(
    carried: &mut BoxFuture<'static, Exit>,
    program: &FakeBrain,
    (name, times): (&str, usize),
) {
    while program.heard(name).len() < times {
        let left =
            std::future::poll_fn(|cx| std::task::Poll::Ready(carried.as_mut().poll(cx).is_ready()));
        assert!(!left.await, "it has left already");
        tokio::time::sleep(std::time::Duration::from_micros(100)).await;
    }
}

/// A program whose session is new knows nothing: it is told all that was
/// said in the thread before what it is asked.
#[tokio::test]
async fn a_program_whose_session_is_new_is_told_all_that_was_said_before() {
    let (home, program, _service) = thinking(forgets()).await;
    let thread = home.say("k1", "One.").await;
    let mut carried = home.carried().unwrap();
    until_posted(&mut carried, &program, 1).await;
    home.stop(me(), thread).await.unwrap();
    assert_eq!(carried.await, Exit::Done);
    home.say("k2", "Two.").await;
    home.carry().await;
    assert_eq!(last(&home, thread).await, "Answered");
    let posts = program.heard("post");
    assert_eq!(texts(&posts[1]["content"]), ["Two."]);
    assert_eq!(texts(&posts[1]["context"]), ["Your person said:\nOne."]);
}

/// A driver whose program took the first post and is slow to answer it. The
/// process that goes on with its session has it, and answers it.
fn holds_its_post() -> impl Fn(&Value) -> Option<Vec<Value>> + Send + Sync + 'static {
    let (post, goes_on) = (Mutex::new(Value::Null), Mutex::new(false));
    move |told| match told["t"].as_str() {
        Some("start") if !told["session"].is_null() => {
            *goes_on.lock().unwrap() = true;
            let held = [post.lock().unwrap().clone()];
            Some(vec![json!({
                "t": "started", "session": told["session"], "fresh": false, "held": held,
            })])
        }
        Some("work") if *goes_on.lock().unwrap() => {
            let post = post.lock().unwrap().clone();
            Some(vec![
                json!({ "t": "accepted", "id": told["id"] }),
                json!({ "t": "said", "message": "m1", "text": "Here I am." }),
                json!({ "t": "idle", "answered": [post], "stop": "end_turn" }),
            ])
        }
        Some("post") => {
            *post.lock().unwrap() = told["id"].clone();
            Some(vec![json!({ "t": "accepted", "id": told["id"] })])
        }
        _ => None,
    }
}

/// The home is closed on a turn whose program took what it was asked. The
/// home that opens names that post to the process that goes on with the
/// session, which has it: it is listened for, and never posted again.
#[tokio::test]
async fn a_post_its_program_has_is_never_posted_again_by_the_home_that_opens() {
    let (home, program, _service) = thinking(holds_its_post()).await;
    let thread = home.say("k1", "Are you there?").await;
    let mut carried = home.carried().unwrap();
    until_posted(&mut carried, &program, 1).await;
    drop(carried);
    aqua::testkit::recovers(&home.aqua).await;
    home.carry().await;
    let read = home.read(me(), thread).await;
    let said: Vec<_> = read.iter().map(|(_, said)| said.as_str()).collect();
    assert_eq!(said[said.len() - 2..], ["aqua: Here I am.", "Answered"]);
    let posts = program.heard("post");
    assert_eq!(posts.len(), 1);
    let started = program.heard("start");
    assert_eq!(started.len(), 2);
    assert_eq!(started[1]["pending"].as_array().unwrap().len(), 1);
}

/// A driver whose program takes what it is posted and is slow to answer.
/// Started again, it holds no post: nobody knows whether it has the first.
fn takes_and_says_nothing() -> impl Fn(&Value) -> Option<Vec<Value>> + Send + Sync + 'static {
    |told| match told["t"].as_str() {
        Some("post") => Some(vec![json!({ "t": "accepted", "id": told["id"] })]),
        _ => None,
    }
}

/// A home that was closed on a turn whose program took what it was asked,
/// and the program.
async fn closed_on_a_post() -> (Home, FakeBrain, FakeBackends, prima::ThreadId) {
    let (home, program, service) = thinking(takes_and_says_nothing()).await;
    let thread = home.say("k1", "Are you there?").await;
    let mut carried = home.carried().unwrap();
    until_posted(&mut carried, &program, 1).await;
    drop(carried);
    (home, program, service, thread)
}

/// The home that opens names the post to the process that goes on with the
/// session, which does not have it: nobody knows whether the program was
/// told. That opening is cut short before it has said so. The one after it
/// names the post again, and does not post it.
#[tokio::test]
async fn a_post_nobody_knows_of_is_not_posted_by_the_opening_after_one_that_was_cut_short() {
    // How often the opening that takes the turn over asks for its step,
    // until the program's session is ended behind it.
    let asks = {
        let (home, _program, _service, _) = closed_on_a_post().await;
        aqua::testkit::recovers(&home.aqua).await;
        let before = home.steps.asked();
        home.carry().await;
        home.steps.asked() - before
    };
    // The last of those that leaves the turn going on when the home cannot
    // do it is the one that writes that nobody knows: the opening is cut
    // short there.
    let mut cut = None;
    for back in 1..=asks {
        let (home, program, service, thread) = closed_on_a_post().await;
        aqua::testkit::recovers(&home.aqua).await;
        let refused = home.steps.asked() + asks - back;
        home.steps.refuses(refused);
        let mut carried = home.carried().unwrap();
        while home.steps.asked() <= refused {
            let left = std::future::poll_fn(|cx| {
                std::task::Poll::Ready(carried.as_mut().poll(cx).is_ready())
            });
            if left.await {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_micros(100)).await;
        }
        drop(carried);
        if last(&home, thread).await == "Working" {
            cut = Some((home, program, service, thread));
            break;
        }
    }
    let (home, program, _service, thread) = cut.expect("an opening is cut short");

    aqua::testkit::recovers(&home.aqua).await;
    home.carry().await;
    assert_eq!(last(&home, thread).await, "Failed");
    let started = program.heard("start");
    assert_eq!(started.len(), 3);
    for start in &started[1..] {
        assert_eq!(start["pending"].as_array().unwrap().len(), 1);
    }
    assert_eq!(program.heard("post").len(), 1);
}

/// A driver whose program is slow to answer the first it is posted. The
/// process that goes on with its session has that post, and answers it
/// before anything else.
fn answers_the_older_first() -> impl Fn(&Value) -> Option<Vec<Value>> + Send + Sync + 'static {
    let (first, goes_on) = (Mutex::new(Value::Null), Mutex::new(false));
    move |told| match told["t"].as_str() {
        Some("start") if !told["session"].is_null() => {
            *goes_on.lock().unwrap() = true;
            let held = [first.lock().unwrap().clone()];
            Some(vec![json!({
                "t": "started", "session": told["session"], "fresh": false, "held": held,
            })])
        }
        Some("work") if *goes_on.lock().unwrap() => {
            let first = first.lock().unwrap().clone();
            Some(vec![
                json!({ "t": "accepted", "id": told["id"] }),
                json!({ "t": "said", "message": "m1", "text": "About the first." }),
                json!({ "t": "idle", "answered": [first], "stop": "end_turn" }),
            ])
        }
        Some("post") if first.lock().unwrap().is_null() => {
            *first.lock().unwrap() = told["id"].clone();
            Some(vec![json!({ "t": "accepted", "id": told["id"] })])
        }
        _ => None,
    }
}

/// Its program took the first question, and its person stopped the turn
/// with a second one waiting. The process that goes on with the session
/// answers the first before anything else: that is no answer to what she
/// asks next.
#[tokio::test]
async fn what_a_program_answers_to_a_stopped_turn_is_no_answer_to_the_next() {
    let (home, program, _service) = thinking(answers_the_older_first()).await;
    let thread = home.say("k1", "One.").await;
    let mut carried = home.carried().unwrap();
    until_posted(&mut carried, &program, 1).await;
    home.say("k2", "Two.").await;
    home.stop(me(), thread).await.unwrap();
    assert_eq!(carried.await, Exit::Done);
    assert!(home.begun().is_none());

    home.say("k3", "Three.").await;
    home.carry().await;
    let read = home.read(me(), thread).await;
    let said: Vec<_> = read.iter().map(|(_, said)| said.as_str()).collect();
    assert_eq!(said[said.len() - 2..], ["aqua: Three.", "Answered"]);
    assert!(!said.contains(&"aqua: About the first."), "{said:?}");
    // It was named the post it had, and posted the third alone.
    let posts = program.heard("post");
    assert_eq!(posts.len(), 2);
    assert_eq!(texts(&posts[1]["content"]), ["Three."]);
}

/// A driver whose program asks for the notes when it is first posted
/// something, is slow to answer the second, and answers what its call came
/// to once it is told that in words.
fn waters_and_is_slow() -> impl Fn(&Value) -> Option<Vec<Value>> + Send + Sync + 'static {
    let posts = Mutex::new(0);
    move |told| {
        if told["t"] != "post" {
            return None;
        }
        let accepted = json!({ "t": "accepted", "id": told["id"] });
        let text = told["content"][0]["text"].as_str().unwrap_or_default();
        if text.starts_with("What the calls you made came to") {
            return Some(vec![
                accepted,
                json!({ "t": "said", "message": "m1", "text": "Watered." }),
                json!({ "t": "idle", "answered": [told["id"]], "stop": "end_turn" }),
            ]);
        }
        let mut posts = posts.lock().unwrap();
        *posts += 1;
        match *posts {
            1 => {
                let asks = json!({ "t": "ask", "ask": "k1", "name": "note-list", "arguments": {} });
                Some(vec![accepted, asks])
            }
            2 => Some(vec![accepted]),
            _ => None,
        }
    }
}

/// A turn nobody watches waits at a card. Its person asks something, says
/// more while that is answered, and stops it. Then she says yes to the
/// older turn, which goes on and answers after all of it. What her stop
/// held back was heard by no program: the one that goes on with the
/// session is told it with what she says next, though its own older turn
/// spoke after it.
#[tokio::test]
async fn what_her_stop_held_back_is_told_to_a_program_that_spoke_after_it() {
    use super::assistant::{asked_on, fires, hears, schedule, workspace};
    let (home, program, _service) = thinking(waters_and_is_slow()).await;
    testing::resident(&home.sanctum, me()).await;
    let thread = workspace(&home).await;
    let schedule = schedule(&home, thread, "Water the plants").await;
    home.tool_says(&asked_on(card()), ScopeSet::new());
    fires(&home, schedule, 1).await;
    home.carry().await;
    assert_eq!(last(&home, thread).await, "Paused");

    let says = |key: &'static str, body: &'static str| {
        let said = json!({ "body": body, "thread": thread });
        let (home, me) = (&home, person(me()));
        async move { home.send(&me, key, said).await.unwrap() }
    };
    says("k1", "Hi").await;
    let mut carried = home.carried().unwrap();
    until_posted(&mut carried, &program, 2).await;
    says("k2", "And tidy up").await;
    home.stop(me(), thread).await.unwrap();
    assert_eq!(carried.await, Exit::Done);
    assert!(home.begun().is_none());

    home.tool_says(&json!({ "notes": { "notes": [] } }), ScopeSet::new());
    testing::settle(&home.sanctum, me(), card(), true).await;
    hears(&home, "aqua.card").await;
    home.carry().await;
    assert!(home.begun().is_none());

    says("k3", "Go on").await;
    home.carry().await;
    assert_eq!(last(&home, thread).await, "Answered");
    let posts = program.heard("post");
    assert_eq!(posts.len(), 4);
    assert_eq!(texts(&posts[3]["content"]), ["Go on"]);
    // What she asked just before her stop is told again where its taking
    // was not written down by then: the program is told once too often
    // before it is told once too little.
    let before = texts(&posts[3]["context"]);
    let unheard = ["Your person said:\nAnd tidy up", "You said:\nWatered."];
    assert!(before.ends_with(&unheard.map(str::to_owned)), "{before:?}");
    let again = &before[..before.len() - 2];
    assert!(
        again.is_empty() || again == ["Your person said:\nHi"],
        "{before:?}"
    );
}

/// A program rests and names a post this turn never made, though it is
/// called as this turn's are. What it said until then is no answer: the
/// turn waits for the one to what it posted.
#[tokio::test]
async fn an_answer_to_a_post_its_turn_never_made_is_no_answer() {
    let (home, _program, _service) = thinking(|told| {
        if told["t"] != "post" {
            return None;
        }
        let id = told["id"].as_str().unwrap();
        let (turn, _) = id.rsplit_once(':').unwrap();
        Some(vec![
            json!({ "t": "accepted", "id": id }),
            json!({ "t": "said", "message": "m1", "text": "Of another." }),
            json!({ "t": "idle", "answered": [format!("{turn}:987")], "stop": "end_turn" }),
            json!({ "t": "said", "message": "m2", "text": "Of this one." }),
            json!({ "t": "idle", "answered": [id], "stop": "end_turn" }),
        ])
    })
    .await;
    let thread = home.say("k1", "Hello?").await;
    home.carry().await;
    let read = home.read(me(), thread).await;
    let said: Vec<_> = read.iter().map(|(_, said)| said.as_str()).collect();
    assert_eq!(said[1..], ["aqua: Of this one.", "Answered"]);
}

/// A driver whose program does not take the first it is posted.
fn takes_nothing_at_first() -> impl Fn(&Value) -> Option<Vec<Value>> + Send + Sync + 'static {
    let posts = Mutex::new(0);
    move |told| {
        if told["t"] != "post" {
            return None;
        }
        let mut posts = posts.lock().unwrap();
        *posts += 1;
        let no = "Claude Code takes nothing just now.";
        (*posts == 1).then(|| vec![FakeBrain::refuses(&told["id"], "skipped", no)])
    }
}

/// What a program did not take told it nothing. It is told that with what
/// its person asks next.
#[tokio::test]
async fn what_a_program_did_not_take_is_told_to_it_with_what_is_asked_next() {
    let (home, program, _service) = thinking(takes_nothing_at_first()).await;
    let thread = home.say("k1", "And tidy up").await;
    home.carry().await;
    assert_eq!(last(&home, thread).await, "Failed");
    home.say("k2", "Go on").await;
    home.carry().await;
    assert_eq!(last(&home, thread).await, "Answered");
    let posts = program.heard("post");
    assert_eq!(posts.len(), 2);
    assert_eq!(texts(&posts[1]["content"]), ["Go on"]);
    let before = ["Your person said:\nAnd tidy up"];
    assert_eq!(texts(&posts[1]["context"]), before);
}

/// A driver whose program is slow to answer the second it is posted, and
/// has lost its session the first time it is started on it again.
fn is_slow_and_forgets_once() -> impl Fn(&Value) -> Option<Vec<Value>> + Send + Sync + 'static {
    let (posts, forgot) = (Mutex::new(0), Mutex::new(false));
    move |told| match told["t"].as_str() {
        Some("start") if !told["session"].is_null() => {
            let mut forgot = forgot.lock().unwrap();
            let first = !std::mem::replace(&mut *forgot, true);
            first.then(|| vec![json!({ "t": "gone" })])
        }
        Some("post") => {
            let mut posts = posts.lock().unwrap();
            *posts += 1;
            (*posts == 2).then(|| vec![json!({ "t": "accepted", "id": told["id"] })])
        }
        _ => None,
    }
}

/// Its program answered her once. The home is closed on her next question,
/// and the program's session is gone by the time the home opens: nobody
/// knows whether it was asked, and the turn says so. The session that is
/// begun in its place heard none of what the one before it did, and is
/// told all of it with what she asks next.
#[tokio::test]
async fn a_session_begun_in_place_of_one_that_is_gone_is_told_all_that_was_said() {
    let (home, program, _service) = thinking(is_slow_and_forgets_once()).await;
    let thread = home.say("k1", "Ada lives in Paris").await;
    home.carry().await;
    assert_eq!(last(&home, thread).await, "Answered");
    home.say("k2", "Hold on").await;
    let mut carried = home.carried().unwrap();
    until_posted(&mut carried, &program, 2).await;
    drop(carried);
    aqua::testkit::recovers(&home.aqua).await;
    home.carry().await;
    assert_eq!(last(&home, thread).await, "Failed");

    home.say("k3", "Where does Ada live?").await;
    home.carry().await;
    assert_eq!(last(&home, thread).await, "Answered");
    let posts = program.heard("post");
    assert_eq!(posts.len(), 3);
    assert_eq!(texts(&posts[2]["content"]), ["Where does Ada live?"]);
    let before = texts(&posts[2]["context"]);
    assert_eq!(before.len(), 3, "{before:?}");
    assert_eq!(before[0], "Your person said:\nAda lives in Paris");
}

/// A driver whose program takes the first it is posted only once its turn
/// is over. Given it then, it takes it, or it does not.
fn takes_the_first_later(
    takes: bool,
) -> impl Fn(&Value) -> Option<Vec<Value>> + Send + Sync + 'static {
    let (first, given) = (Mutex::new(Value::Null), Mutex::new(0));
    move |told| {
        if told["t"] != "post" {
            return None;
        }
        let mut first = first.lock().unwrap();
        if first.is_null() {
            *first = told["id"].clone();
        }
        if *first != told["id"] {
            return None;
        }
        let mut given = given.lock().unwrap();
        *given += 1;
        match *given {
            1 => Some(vec![
                json!({ "t": "later", "id": told["id"] }),
                json!({ "t": "idle", "answered": [], "stop": "end_turn" }),
            ]),
            _ if takes => None,
            _ => {
                let no = "Claude Code takes nothing just now.";
                Some(vec![FakeBrain::refuses(&told["id"], "skipped", no)])
            }
        }
    }
}

/// What a program is to take later, it has not taken: given it once its
/// turn is over, it does not take it, and the turn fails. It heard none of
/// it, and is told it with what its person asks next.
#[tokio::test]
async fn what_a_program_was_to_take_later_and_did_not_is_told_with_what_is_asked_next() {
    let (home, program, _service) = thinking(takes_the_first_later(false)).await;
    let thread = home.say("k1", "And tidy up").await;
    home.carry().await;
    assert_eq!(last(&home, thread).await, "Failed");
    home.say("k2", "Go on").await;
    home.carry().await;
    assert_eq!(last(&home, thread).await, "Answered");
    let posts = program.heard("post");
    assert_eq!(posts.len(), 3);
    assert_eq!(posts[0]["id"], posts[1]["id"]);
    assert_eq!(texts(&posts[2]["content"]), ["Go on"]);
    let before = ["Your person said:\nAnd tidy up"];
    assert_eq!(texts(&posts[2]["context"]), before);
}

/// What a program took later and answered, it has heard: it is told none
/// of it again.
#[tokio::test]
async fn what_a_program_took_later_and_answered_is_not_told_to_it_again() {
    let (home, program, _service) = thinking(takes_the_first_later(true)).await;
    let thread = home.say("k1", "And tidy up").await;
    home.carry().await;
    let read = home.read(me(), thread).await;
    let said: Vec<_> = read.iter().map(|(_, said)| said.as_str()).collect();
    assert_eq!(said[1..], ["aqua: And tidy up", "Answered"]);
    home.say("k2", "Go on").await;
    home.carry().await;
    assert_eq!(last(&home, thread).await, "Answered");
    let posts = program.heard("post");
    assert_eq!(posts.len(), 3);
    assert_eq!(texts(&posts[2]["content"]), ["Go on"]);
    assert_eq!(texts(&posts[2]["context"]), Vec::<String>::new());
}

/// Somewhere else its person reads.
fn studio() -> ScopeId {
    ScopeId::Shared(SharedThreadId::mint(1, [9; 10]))
}

/// A driver whose program lists the notes each time it is posted something
/// new, and says nothing once it has them. What its calls came to it answers
/// when it is told that in words.
fn listens() -> impl Fn(&Value) -> Option<Vec<Value>> + Send + Sync + 'static {
    move |told| {
        let accepted = json!({ "t": "accepted", "id": told["id"] });
        let text = told["content"][0]["text"].as_str().unwrap_or_default();
        match told["t"].as_str() {
            Some("post") if text.starts_with("What the calls you made came to") => Some(vec![
                accepted,
                json!({ "t": "said", "message": "m1", "text": "You have none." }),
                json!({ "t": "idle", "answered": [told["id"]], "stop": "end_turn" }),
            ]),
            Some("post") if text == "What do I know?" => Some(vec![
                accepted,
                json!({ "t": "ask", "ask": "k1", "name": "note-list", "arguments": {} }),
            ]),
            Some("answer") => Some(vec![accepted]),
            _ => None,
        }
    }
}

/// The same, whose session is gone by the next start that would go on with it
/// once `is_gone` says so. Each session it has it calls the same.
fn listens_and_forgets(
    is_gone: Arc<AtomicBool>,
) -> impl Fn(&Value) -> Option<Vec<Value>> + Send + Sync + 'static {
    let listens = listens();
    move |told| {
        let resumes = told["t"] == "start" && !told["session"].is_null();
        if resumes && is_gone.swap(false, Ordering::Relaxed) {
            return Some(vec![json!({ "t": "gone" })]);
        }
        listens(told)
    }
}

/// What `turn` has read is its person's own, and what is named besides.
async fn has_read(home: &Home, turn: prima::TurnId, besides: &[ScopeId]) {
    let own = ScopeId::Athanor(athanor_of(me()));
    let read = besides.iter().copied().chain([own]).collect();
    assert_eq!(home.drew(turn).await, read);
}

/// A program is given the scrolls its person uses before it is told anything,
/// and answers from them: the turn has read what those were written from.
#[tokio::test]
async fn a_turn_has_read_what_the_scrolls_of_its_program_were_written_from() {
    let (home, _program, _service) = thinking(|_| None).await;
    let shelf = Arc::new(Shelf::default().compendium(home.sanctum.clone()));
    let sums = || {
        let named = prima::EntryRef::parse("s:local.sums:1.0.0").unwrap();
        testkit::scroll(&named, &[("SKILL.md", b"# Sums")])
    };
    let (own, from) = (athanor_of(me()), ScopeSet::from_iter([studio()]));
    testkit::uses(&shelf, own, &[sums()]).await.unwrap();
    testkit::made_anew(&shelf, own, sums(), from).await.unwrap();
    let thread = home.say("k1", "Hello.").await;
    home.carry().await;
    has_read(&home, turn(&home, thread).await, &[studio()]).await;
}

/// `me` says `body` in `thread`, and the turn that answers it.
async fn asks_in(home: &Home, thread: prima::ThreadId, body: &str) -> prima::TurnId {
    let said = json!({ "body": body, "thread": thread });
    let key = Digest::of(body.as_bytes()).hex();
    home.send(&person(me()), &key, said).await.unwrap();
    home.carry().await;
    let turn = *turns_of(home, thread).await.last().unwrap();
    let said = did(home, turn).await;
    assert_eq!(last(home, thread).await, "Answered", "{body} {said}");
    turn
}

/// `me` asks in `thread`, where the program is told what came from the
/// studio, and stops it before it says a word of that.
async fn hears_of_the_studio(home: &Home, program: &FakeBrain, thread: prima::ThreadId) {
    let none = json!({ "notes": { "notes": [] } });
    home.tool_says(&none, ScopeSet::from_iter([studio()]));
    let asks = json!({ "body": "What do I know?", "thread": thread });
    home.send(&person(me()), "studio", asks).await.unwrap();
    let mut carried = home.carried().unwrap();
    until_told(&mut carried, program, ("answer", 1)).await;
    home.stop(me(), thread).await.unwrap();
    assert_eq!(carried.await, Exit::Done);
}

/// A program remembers all that was said in its session, also what no message
/// of the thread tells. Whoever goes on with the session has read that.
#[tokio::test]
async fn a_turn_that_goes_on_with_a_session_has_read_what_the_turns_before_it_had() {
    let (home, program, _service) = thinking(listens()).await;
    let thread = super::assistant::workspace(&home).await;
    hears_of_the_studio(&home, &program, thread).await;

    let again = asks_in(&home, thread, "Again.").await;
    assert_eq!(program.heard("start")[1]["session"], "session-1");
    has_read(&home, again, &[studio()]).await;
}

/// A program may call a new session what it called another, which is gone:
/// neither the turn that begins it nor the next that is in it has read what
/// that one heard.
#[tokio::test]
async fn a_session_begun_in_place_of_one_of_its_name_has_heard_nothing_of_it() {
    let is_gone = Arc::new(AtomicBool::default());
    let (home, program, _service) = thinking(listens_and_forgets(is_gone.clone())).await;
    let thread = super::assistant::workspace(&home).await;
    hears_of_the_studio(&home, &program, thread).await;

    is_gone.store(true, Ordering::Relaxed);
    let begins = asks_in(&home, thread, "Again.").await;
    has_read(&home, begins, &[]).await;
    let goes_on = asks_in(&home, thread, "And again.").await;
    has_read(&home, goes_on, &[]).await;
    let started: Vec<_> = program
        .heard("start")
        .iter()
        .map(|it| it["session"].clone())
        .collect();
    assert_eq!(started, [Value::Null, json!("session-1"), Value::Null]);
}

/// A driver whose program, asked whether it is green, answers first what
/// another session of its own wrote to it.
fn is_written_to() -> impl Fn(&Value) -> Option<Vec<Value>> + Send + Sync + 'static {
    let listens = listens();
    move |told| {
        if told["content"][0]["text"] != "Is it green?" {
            return listens(told);
        }
        let rests =
            |answered: Value| json!({ "t": "idle", "answered": answered, "stop": "end_turn" });
        Some(vec![
            json!({ "t": "accepted", "id": told["id"] }),
            json!({ "t": "written" }),
            json!({ "t": "said", "message": "m1", "text": "Noted." }),
            rests(json!([])),
            json!({ "t": "said", "message": "m2", "text": "It is." }),
            rests(json!([told["id"]])),
        ])
    }
}

/// The driver says that another session of the program's wrote to the one a
/// turn is in. It may have written anything it heard, so the turn has read
/// what the turns of that one had, and says so of all it says after: also
/// where the home could not do something just then, whatever that was, and
/// did it again.
#[tokio::test]
async fn a_turn_whose_program_was_written_to_by_another_session_has_read_what_that_had() {
    let mut nth = None;
    loop {
        let (home, program, _service) = thinking(is_written_to()).await;
        let thread = super::assistant::workspace(&home).await;
        hears_of_the_studio(&home, &program, thread).await;
        let other = home.say("k1", "Hello.").await;
        home.carry().await;
        has_read(&home, *turns_of(&home, other).await.last().unwrap(), &[]).await;

        let said = json!({ "body": "Is it green?", "thread": other });
        home.send(&person(me()), "green", said).await.unwrap();
        let before = home.steps.asked();
        if let Some(nth) = nth {
            home.steps.refuses(before + nth);
        }
        home.carry().await;
        let asks = home.steps.asked() - before;
        let ended = last(&home, other).await;
        // The program itself may be what the home could not see to.
        if nth.is_none() || ended == "Answered" {
            let read = home.read(me(), other).await;
            let said: Vec<_> = read.iter().map(|(_, said)| said.as_str()).collect();
            assert_eq!(
                said[said.len() - 2..],
                ["aqua: It is.", "Answered"],
                "{nth:?}"
            );
            let turn = *turns_of(&home, other).await.last().unwrap();
            has_read(&home, turn, &[studio()]).await;
            let next = asks_in(&home, other, "And now?").await;
            has_read(&home, next, &[studio()]).await;
        }
        nth = Some(nth.map_or(0, |nth: usize| nth + 1));
        if nth.is_some_and(|nth| nth >= asks) {
            break;
        }
    }
}

/// A turn in a thread of its own that has read nothing yet and waits for what
/// its program says next, and whoever carries it.
struct Waits {
    home: Home,
    program: FakeBrain,
    service: FakeBackends,
    /// The process of the program.
    session: String,
    thread: prima::ThreadId,
    /// What starts it, as often as whoever carried it is gone.
    work: Work,
    carried: BoxFuture<'static, Exit>,
}

async fn waits_for_its_program() -> Waits {
    let answers = is_written_to();
    let (home, program, service) = thinking(move |told| {
        let mut says = answers(told)?;
        if told["content"][0]["text"] == "Is it green?" {
            says.truncate(1);
        }
        Some(says)
    })
    .await;
    testing::resident(&home.sanctum, me()).await;
    let thread = super::assistant::workspace(&home).await;
    hears_of_the_studio(&home, &program, thread).await;
    let other = home.say("k1", "Hello.").await;
    home.carry().await;
    let said = json!({ "body": "Is it green?", "thread": other });
    home.send(&person(me()), "green", said).await.unwrap();
    let work = home.begun().unwrap();
    let mut carried = work(Token::default());
    until_posted(&mut carried, &program, 3).await;
    // Whoever asks for what the program says next is through with all it said.
    let session = service.until_running(1).await[0].0.clone();
    tokio::select! {
        biased;
        left = &mut carried => panic!("it has left already: {left:?}"),
        () = service.until_heard_out(&session) => {}
    }
    Waits {
        home,
        program,
        service,
        session,
        thread: other,
        work,
        carried,
    }
}

impl Waits {
    /// The program is told by another session what the studio says, answers the
    /// turn with that, and is done. The home cannot write down what the turn has
    /// read by it, however often it tries, for as long as it is busy.
    async fn is_told(&mut self) {
        let asked = self.home.steps.asked();
        self.home.steps.is_busy(true);
        let post = self.program.heard("post").last().unwrap()["id"].clone();
        self.says_who_wrote(&[post]);
        // One that asks for what comes next has not tried to write it down.
        while self.home.steps.asked() == asked {
            tokio::select! {
                biased;
                left = &mut self.carried => panic!("it has left already: {left:?}"),
                () = self.service.until_heard_out(&self.session) => panic!("it goes on without"),
                () = tokio::time::sleep(Duration::from_millis(1)) => {}
            }
        }
    }

    /// The turn's program says that another session wrote to it, and has
    /// answered those posts with that.
    fn says_who_wrote(&self, answered: &[Value]) {
        let work = self.program.heard("work").last().unwrap()["work"].clone();
        let lines = vec![
            json!({ "t": "written" }),
            json!({ "t": "idle", "answered": answered, "stop": "end_turn" }),
        ];
        let work = work.as_str().unwrap();
        FakeBrain::says(&self.service, &self.session, work, lines);
    }

    /// Whoever carried the turn is gone, and nothing starts them again.
    fn is_left(&mut self) {
        self.carried = Box::pin(std::future::ready(Exit::Done));
        self.work = Box::new(|_| Box::pin(std::future::ready(Exit::Done)));
    }

    /// The turn has read the studio, and so has the next that goes on with
    /// its session.
    async fn has_read_the_studio(&self) {
        let turn = *turns_of(&self.home, self.thread).await.last().unwrap();
        has_read(&self.home, turn, &[studio()]).await;
        let next = asks_in(&self.home, self.thread, "And now?").await;
        let started = self.program.heard("start");
        assert_eq!(started.last().unwrap()["session"], "session-1");
        has_read(&self.home, next, &[studio()]).await;
    }
}

/// What the turn's program was told by another session is not lost with the
/// turn, where its person stops it before that could be written down.
#[tokio::test]
async fn a_stop_loses_nothing_of_what_another_session_wrote_to_the_turns_program() {
    let mut turn = waits_for_its_program().await;
    turn.is_told().await;
    turn.home.stop(me(), turn.thread).await.unwrap();
    turn.home.steps.is_busy(false);
    assert_eq!((&mut turn.carried).await, Exit::Done);
    assert_eq!(last(&turn.home, turn.thread).await, "Stopped");
    turn.has_read_the_studio().await;
}

/// Nor where its person stops it while the word of that is still on its way, or
/// nobody has said it yet.
#[tokio::test]
async fn a_stop_loses_nothing_of_what_the_turns_program_was_told_and_nobody_heard_of() {
    for is_on_its_way in [true, false] {
        let mut turn = waits_for_its_program().await;
        if is_on_its_way {
            turn.says_who_wrote(&[]);
        }
        turn.home.stop(me(), turn.thread).await.unwrap();
        assert_eq!((&mut turn.carried).await, Exit::Done);
        assert_eq!(last(&turn.home, turn.thread).await, "Stopped");
        turn.has_read_the_studio().await;
    }
}

/// A program rests between two turns of a thread, and another session of its
/// own writes to it there. Its driver says that it began something, and by whom
/// that was once it has its next work. Where its process is gone by then, the
/// next turn has read what that one may have said; and where nothing came to it
/// that the turn has not.
#[tokio::test]
async fn what_another_session_wrote_to_a_program_at_rest_is_not_lost_with_its_process() {
    for (woke, besides) in [(true, &[studio()][..]), (false, &[])] {
        let (home, program, service) = thinking(listens()).await;
        testing::resident(&home.sanctum, me()).await;
        let thread = super::assistant::workspace(&home).await;
        hears_of_the_studio(&home, &program, thread).await;
        let other = home.say("k1", "Hello.").await;
        home.carry().await;
        has_read(&home, *turns_of(&home, other).await.last().unwrap(), &[]).await;

        let process = service.until_running(1).await[0].0.clone();
        if woke {
            FakeBrain::says(&service, &process, "", vec![json!({ "t": "woke" })]);
            service.until_at_work(&process).await;
        }
        let mut ended = home.sanctum.store().signal(opus::SESSION_ENDED);
        ended.borrow_and_update();
        service.has(&process, vec![Does::Exits(0)]);
        ended.changed().await.unwrap();
        for body in ["And now?", "And then?"] {
            let next = asks_in(&home, other, body).await;
            has_read(&home, next, besides).await;
        }
        let started = program.heard("start");
        assert_eq!(started.last().unwrap()["session"], "session-1", "{woke}");
    }
}

/// What a program calls for another session it calls with all that one may have
/// read: whoever reads the call's answer, or its words in a shared thread, is
/// asked about by that. So it is where the driver says that another wrote, where
/// the program began something by itself as it rested, and where it calls before
/// it took a word of the home's. A stop at that very call loses nothing of it,
/// for the turn and for the next.
#[tokio::test]
async fn a_call_that_may_be_for_another_session_has_read_all_that_one_may_have() {
    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    enum Calls {
        ForTheHome,
        Written,
        Woken,
        Unasked,
    }
    for (calls, besides) in [
        (Calls::ForTheHome, &[][..]),
        (Calls::Written, &[studio()]),
        (Calls::Woken, &[studio()]),
        (Calls::Unasked, &[studio()]),
    ] {
        let (answers, is_early) = (listens(), Arc::new(AtomicBool::new(false)));
        let early = is_early.clone();
        let (home, program, service) = thinking(move |told| {
            let accepted = json!({ "t": "accepted", "id": told["id"] });
            let asks = json!({ "t": "ask", "ask": "k9", "name": "note-list", "arguments": {} });
            if told["t"] == "work" && early.swap(false, Ordering::Relaxed) {
                return Some(vec![accepted, asks]);
            }
            if told["content"][0]["text"] != "Is it green?" {
                return answers(told);
            }
            Some(match calls {
                Calls::Written => vec![accepted, json!({ "t": "written" }), asks],
                Calls::ForTheHome | Calls::Woken => vec![accepted, asks],
                Calls::Unasked => vec![accepted],
            })
        })
        .await;
        testing::resident(&home.sanctum, me()).await;
        let thread = super::assistant::workspace(&home).await;
        hears_of_the_studio(&home, &program, thread).await;
        let other = home.say("k1", "Hello.").await;
        home.carry().await;
        if calls == Calls::Woken {
            let process = service.until_running(1).await[0].0.clone();
            FakeBrain::says(&service, &process, "", vec![json!({ "t": "woke" })]);
            service.until_at_work(&process).await;
        }
        is_early.store(calls == Calls::Unasked, Ordering::Relaxed);

        let made = home.calls_made().len();
        let (goes_on, held) = super::turns::held_up();
        home.before_the_answer(held.unwrap());
        home.tool_says(&json!({ "notes": { "notes": [] } }), ScopeSet::new());
        let said = json!({ "body": "Is it green?", "thread": other });
        home.send(&person(me()), "green", said).await.unwrap();
        let mut carried = home.carried().unwrap();
        let is_called = async {
            while home.calls_made().len() == made {
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
        };
        tokio::select! {
            left = &mut carried => panic!("{calls:?}: it has left already: {left:?}"),
            () = is_called => {}
        }
        let turn = *turns_of(&home, other).await.last().unwrap();
        let own = ScopeId::Athanor(athanor_of(me()));
        let read: ScopeSet = besides.iter().copied().chain([own]).collect();
        assert_eq!(home.drawn(turn, 1).await, read, "{calls:?}, as it is made");

        home.stop(me(), other).await.unwrap();
        drop(goes_on);
        assert_eq!(carried.await, Exit::Done);
        has_read(&home, turn, besides).await;
        let next = asks_in(&home, other, "And now?").await;
        has_read(&home, next, besides).await;
    }
}

/// The same where the home is closed then: whoever takes the turn over, or
/// ends it, does not know what its program said last. That may be its person,
/// or the home as it opens, where their account was closed meanwhile.
#[tokio::test]
async fn a_home_that_is_closed_loses_nothing_of_what_another_session_wrote_to_a_program() {
    for (then, ended) in [
        ("it goes on", "Failed"),
        ("it is stopped", "Stopped"),
        ("it is over for good", "Stopped"),
    ] {
        let mut turn = waits_for_its_program().await;
        turn.is_told().await;
        turn.is_left();
        turn.home.steps.is_busy(false);
        let (home, thread) = (&turn.home, turn.thread);
        if then == "it is stopped" {
            home.stop(me(), thread).await.unwrap();
        }
        if then == "it is over for good" {
            let sanctum = home.sanctum.clone();
            let closes = home.sanctum.store().write(arca::Lane::Control, move |tx| {
                testing::closes_account(&sanctum, tx, &format!("of {}", me()))
            });
            closes.await.unwrap();
            testing::resumes(&home.sanctum, me()).await;
        }
        aqua::testkit::recovers(&home.aqua).await;
        home.carry().await;
        assert_eq!(last(home, thread).await, ended, "{then}");
        turn.has_read_the_studio().await;
    }
}

/// Whoever carries a turn may be gone, and be started again for the same: it
/// goes on, or its person stops it before that. Nor is anything lost by it of
/// what they had heard, or had not come to hear.
#[tokio::test]
async fn whoever_is_started_again_loses_nothing_of_what_another_session_wrote() {
    for (is_told, is_stopped) in [(true, false), (true, true), (false, false), (false, true)] {
        let mut turn = waits_for_its_program().await;
        if is_told {
            turn.is_told().await;
        }
        turn.carried = Box::pin(std::future::ready(Exit::Done));
        turn.home.steps.is_busy(false);
        if is_stopped {
            turn.home.stop(me(), turn.thread).await.unwrap();
        }
        assert_eq!((turn.work)(Token::default()).await, Exit::Done);
        let ended = if is_stopped { "Stopped" } else { "Failed" };
        assert_eq!(last(&turn.home, turn.thread).await, ended);
        turn.has_read_the_studio().await;
    }
}

/// While its person's account cannot be read nobody goes on with the turn, and
/// whoever carried it leaves it. Whoever hears that it is read again takes the
/// turn up, unless its person stops it before.
#[tokio::test]
async fn an_account_that_is_read_again_loses_nothing_of_what_another_session_wrote() {
    for ended in ["Failed", "Stopped"] {
        let mut turn = waits_for_its_program().await;
        turn.is_told().await;
        testing::pauses(&turn.home.sanctum, me()).await;
        turn.home.steps.is_busy(false);
        assert_eq!((&mut turn.carried).await, Exit::Done);
        turn.is_left();
        if ended == "Stopped" {
            turn.home.stop(me(), turn.thread).await.unwrap();
        }
        testing::resumes(&turn.home.sanctum, me()).await;
        hears(&turn.home, "aqua.next").await;
        turn.home.carry().await;
        assert_eq!(last(&turn.home, turn.thread).await, ended);
        turn.has_read_the_studio().await;
    }
}

/// A turn goes on from a card in the session it was in. Before its program
/// does, it calls a new session of another thread the same: which of the two
/// it goes on with then nobody knows. The turn has nothing of it and says so,
/// and the next in its thread begins one anew.
#[tokio::test]
async fn a_turn_goes_on_with_no_session_whose_name_was_given_away_while_it_waited_for_it() {
    use super::assistant::{asked_on, fires, schedule, workspace};
    let (listens, is_slow) = (listens(), Arc::new(AtomicBool::default()));
    let slow = is_slow.clone();
    let (home, program, service) = thinking(move |told| {
        let resumes = told["t"] == "start" && !told["session"].is_null();
        if resumes && slow.swap(false, Ordering::Relaxed) {
            return Some(Vec::new());
        }
        listens(told)
    })
    .await;
    testing::resident(&home.sanctum, me()).await;
    let thread = workspace(&home).await;
    let schedule = schedule(&home, thread, "What do I know?").await;
    home.tool_says(&asked_on(card()), ScopeSet::new());
    fires(&home, schedule, 1).await;
    home.carry().await;
    assert_eq!(last(&home, thread).await, "Paused");

    is_slow.store(true, Ordering::Relaxed);
    says_yes(&home).await;
    let mut goes_on = home.carried().unwrap();
    until_told(&mut goes_on, &program, ("start", 2)).await;
    assert_eq!(program.heard("start")[1]["session"], "session-1");
    let resumed = service.until_running(1).await[0].0.clone();
    let other = home.say("k1", "Hello.").await;
    home.carry().await;
    hears_of_the_studio(&home, &program, other).await;

    let started = json!({ "t": "started", "session": "session-1", "fresh": false, "held": [] });
    FakeBrain::says(&service, &resumed, "", vec![started]);
    assert_eq!(goes_on.await, Exit::Done);
    let turn = *turns_of(&home, thread).await.last().unwrap();
    let said = did(&home, turn).await;
    assert_eq!(last(&home, thread).await, "Failed", "{said}");
    assert!(said.contains("lost its place in this thread"), "{said}");
    has_read(&home, turn, &[]).await;

    let next = asks_in(&home, thread, "Once more.").await;
    assert_eq!(
        program.heard("start").last().unwrap()["session"],
        Value::Null
    );
    has_read(&home, next, &[]).await;
}

/// A turn waits at a card, and another program answers what is asked next.
/// The card is settled, and the first says what came of it after the second
/// spoke: though both call their session the same, the second did not hear
/// that, and is told it with what is asked then.
#[tokio::test]
async fn a_program_is_told_what_another_said_whose_session_is_called_the_same() {
    use super::assistant::{asked_on, fires, hears, schedule, workspace};
    let (home, program, _service) = thinking(listens()).await;
    testing::resident(&home.sanctum, me()).await;
    has_second(&home).await;
    let thread = workspace(&home).await;
    let schedule = schedule(&home, thread, "What do I know?").await;
    home.tool_says(&asked_on(card()), ScopeSet::new());
    fires(&home, schedule, 1).await;
    home.carry().await;
    assert_eq!(last(&home, thread).await, "Paused");

    thinks_with(&home, "second", "c2").await;
    asks_in(&home, thread, "Hello.").await;
    home.tool_says(&json!({ "notes": { "notes": [] } }), ScopeSet::new());
    testing::settle(&home.sanctum, me(), card(), true).await;
    hears(&home, "aqua.card").await;
    home.carry().await;

    asks_in(&home, thread, "What did it say?").await;
    let posts = program.heard("post");
    let last = posts.last().unwrap();
    assert_eq!(texts(&last["content"]), ["What did it say?"]);
    let before = texts(&last["context"]);
    let late = "You said:\nYou have none.";
    assert!(before.iter().any(|it| it == late), "{before:?}");
}

/// What a program calls a session is a name of its own. Another program that
/// calls one the same has another, and is not asked to go on with it, and the
/// first goes on with its own where that was. Once a program calls a new
/// session so, it can be asked for no older one by that name.
#[tokio::test]
async fn a_session_is_gone_on_with_by_the_program_that_has_it_and_by_no_other() {
    let (home, program, _service) = thinking(listens()).await;
    has_second(&home).await;
    let thread = super::assistant::workspace(&home).await;
    hears_of_the_studio(&home, &program, thread).await;
    let started = || program.heard("start").last().unwrap()["session"].clone();

    thinks_with(&home, "second", "c2").await;
    let daily = home.say("k1", "Hello.").await;
    home.carry().await;
    has_read(&home, *turns_of(&home, daily).await.last().unwrap(), &[]).await;
    assert_eq!(started(), Value::Null);

    thinks_with(&home, "thinker", "c3").await;
    let its_own = asks_in(&home, thread, "Go on.").await;
    assert_eq!(started(), "session-1");
    has_read(&home, its_own, &[studio()]).await;

    let anew = asks_in(&home, daily, "And you?").await;
    assert_eq!(started(), Value::Null);
    has_read(&home, anew, &[]).await;

    asks_in(&home, thread, "Once more.").await;
    assert_eq!(started(), Value::Null);
    assert_eq!(program.heard("start").len(), 5);
}

/// A turn that waited at a card goes on in its session, which a later turn of
/// the thread went on with meanwhile: the program tells it what it heard then.
#[tokio::test]
async fn a_turn_that_goes_on_from_a_card_has_read_what_its_session_heard_meanwhile() {
    use super::assistant::{asked_on, fires, hears, schedule, workspace};
    let (home, program, _service) = thinking(listens()).await;
    testing::resident(&home.sanctum, me()).await;
    let thread = workspace(&home).await;
    let schedule = schedule(&home, thread, "What do I know?").await;
    home.tool_says(&asked_on(card()), ScopeSet::new());
    fires(&home, schedule, 1).await;
    home.carry().await;
    assert_eq!(last(&home, thread).await, "Paused");
    let waits = *turns_of(&home, thread).await.last().unwrap();
    has_read(&home, waits, &[]).await;

    hears_of_the_studio(&home, &program, thread).await;
    home.tool_says(&json!({ "notes": { "notes": [] } }), ScopeSet::new());
    testing::settle(&home.sanctum, me(), card(), true).await;
    hears(&home, "aqua.card").await;
    home.carry().await;
    assert_eq!(last(&home, thread).await, "Answered");
    assert_eq!(*turns_of(&home, thread).await.last().unwrap(), waits);
    has_read(&home, waits, &[studio()]).await;
}

/// A session that was said to be gone is over for whichever turn would go on
/// with it, though its program has one of that name by then: a turn that
/// waited at a card begins one anew.
#[tokio::test]
async fn a_turn_that_goes_on_from_a_card_goes_on_with_no_session_that_was_said_to_be_gone() {
    use super::assistant::{asked_on, fires, hears, schedule, workspace};
    let is_gone = Arc::new(AtomicBool::default());
    let (home, program, _service) = thinking(listens_and_forgets(is_gone.clone())).await;
    testing::resident(&home.sanctum, me()).await;
    let thread = workspace(&home).await;
    let schedule = schedule(&home, thread, "What do I know?").await;
    home.tool_says(&asked_on(card()), ScopeSet::new());
    fires(&home, schedule, 1).await;
    home.carry().await;
    let waits = *turns_of(&home, thread).await.last().unwrap();
    hears_of_the_studio(&home, &program, thread).await;
    is_gone.store(true, Ordering::Relaxed);
    asks_in(&home, thread, "Again.").await;

    home.tool_says(&json!({ "notes": { "notes": [] } }), ScopeSet::new());
    testing::settle(&home.sanctum, me(), card(), true).await;
    hears(&home, "aqua.card").await;
    home.carry().await;
    assert_eq!(last(&home, thread).await, "Answered");
    assert_eq!(
        program.heard("start").last().unwrap()["session"],
        Value::Null
    );
    has_read(&home, waits, &[]).await;
}

/// A program that ends its turn without a word is said to have failed, and not
/// that a model said nothing: its person is led to their programs.
#[tokio::test]
async fn a_program_that_says_nothing_is_told_of_as_a_program() {
    let rests = |told: &Value| {
        (told["t"] == "post").then(|| {
            vec![
                json!({ "t": "accepted", "id": told["id"] }),
                json!({ "t": "idle", "answered": [told["id"]], "stop": "end_turn" }),
            ]
        })
    };
    let (home, _, _service) = thinking(rests).await;
    let thread = home.say("k1", "Hello.").await;
    home.carry().await;
    assert_eq!(last(&home, thread).await, "Failed");
    let why = unanswered(&home, thread).await;
    assert_eq!(why, Some(Unanswered::ProgramFailed));
}

/// More is asked while a program answers than it is told at once. It is told all
/// of it, in as many turns as that takes, and none is answered that it was not
/// told.
#[tokio::test]
async fn a_program_is_told_all_that_was_asked_while_it_was_at_work() {
    let (home, program, _service) = thinking(|_| None).await;
    let thread = home.say("k0", "Begin.").await;
    for part in 1..=10 {
        let body = format!("Pending {part}: {}", "a".repeat(29_980));
        assert_eq!(home.say(&format!("k{part}"), &body).await, thread);
    }
    home.carry().await;
    assert_eq!(last(&home, thread).await, "Answered");
    let posts = program.heard("post");
    // Which of them each turn answers: each once, and in their order.
    let asked = posts.iter().flat_map(|post| {
        let told = [texts(&post["context"]), texts(&post["content"])].concat();
        let parts = told.into_iter().filter_map(|said| {
            let (_, rest) = said.split_once("Pending ")?;
            rest.split_once(':')?.0.parse::<u32>().ok()
        });
        parts.collect::<Vec<_>>()
    });
    assert_eq!(asked.collect::<Vec<_>>(), (1..=10).collect::<Vec<_>>());
    assert_eq!(posts.len(), 3);
}

/// A program is told the newest of what was said where it is asked beside,
/// whatever long messages come before that, and that there was more.
#[tokio::test]
async fn a_program_is_told_the_newest_of_a_thread_it_is_asked_beside() {
    let (home, program, _service) = thinking(|_| None).await;
    testing::resident(&home.sanctum, me()).await;
    let thread = testing::people().thread;
    testing::sits(&home.sanctum, thread, &[me()]).await;
    let long = "Notes from the meeting. ".repeat(1_200);
    let mut said: Vec<_> = (0..10).map(|part| format!("Part {part}. {long}")).collect();
    said.push("Tuesday at three.".to_owned());
    for (at, body) in said.iter().enumerate() {
        let says = json!({ "thread": thread, "body": body });
        home.send(&person(me()), &format!("k{at}"), says)
            .await
            .unwrap();
    }
    let aside = json!({ "thread": thread, "aside": true, "body": "When did we agree to meet?" });
    home.send(&person(me()), "aside", aside).await.unwrap();
    home.carry().await;
    let posts = program.heard("post");
    let [post] = &posts[..] else {
        panic!("{} posts", posts.len())
    };
    assert_eq!(texts(&post["content"]), ["When did we agree to meet?"]);
    let context = texts(&post["context"]);
    let [beside] = &context[..] else {
        panic!("{} blocks", context.len())
    };
    assert!(beside.ends_with(r#""said":"Tuesday at three."}"#));
    assert!(beside.contains("Part 9.") && !beside.contains("Part 0."));
    assert!(beside.contains("Not all of its latest messages are here"));
}

/// A turn of hers waits at a card as she says something and stops it before her
/// program is told. That turn goes on by her yes, which tells the program what
/// came of its call and nothing else: what she had said is still to be told, and
/// is with what she says next.
#[tokio::test]
async fn what_a_program_was_not_told_is_told_it_though_an_older_turn_went_on_since() {
    use super::assistant::{asked_on, fires, hears, schedule, workspace};
    let (home, program, _service) = thinking(listens()).await;
    testing::resident(&home.sanctum, me()).await;
    let thread = workspace(&home).await;
    let schedule = schedule(&home, thread, "What do I know?").await;
    home.tool_says(&asked_on(card()), ScopeSet::new());
    fires(&home, schedule, 1).await;
    home.carry().await;
    let held_back = "It is about tennis.";
    let says = json!({ "body": held_back, "thread": thread });
    home.send(&person(me()), "k1", says).await.unwrap();
    let work = home.begun().expect("the next turn begins");
    home.stop(me(), thread).await.unwrap();
    drop(work);
    assert_eq!(program.heard("post").len(), 1);

    home.tool_says(&json!({ "notes": { "notes": [] } }), ScopeSet::new());
    testing::settle(&home.sanctum, me(), card(), true).await;
    hears(&home, "aqua.card").await;
    home.carry().await;
    assert_eq!(last(&home, thread).await, "Answered");
    asks_in(&home, thread, "And what else?").await;
    asks_in(&home, thread, "Is that all?").await;
    let posts = program.heard("post");
    let told = |nth: usize| {
        texts(&posts[nth]["context"])
            .join("\n")
            .matches(held_back)
            .count()
    };
    assert_eq!((posts.len(), [told(1), told(2), told(3)]), (4, [0, 1, 0]));
}

/// More was held back by her stop than her program is told at once. It is told
/// the newest of that with what she says next, and the rest with what she says
/// after: each once.
#[tokio::test]
async fn what_was_too_much_to_be_told_at_once_is_told_next() {
    let (home, program, _service) = thinking(|_| None).await;
    let thread = home.say("k0", "Begin.").await;
    home.carry().await;
    for part in 1..=10 {
        let body = format!("Part {part}: {}", "a".repeat(29_980));
        home.say(&format!("k{part}"), &body).await;
    }
    let work = home.begun().expect("the first of them is answered");
    home.stop(me(), thread).await.unwrap();
    drop(work);
    for body in ["And now?", "And then?", "And after that?"] {
        asks_in(&home, thread, body).await;
    }
    let posts = program.heard("post");
    let parts = |nth: usize| {
        let told = texts(&posts[nth]["context"]).join("\n");
        let parts = (1..=10).filter(|part| told.contains(&format!("Part {part}:")));
        (
            parts.collect::<Vec<u32>>(),
            told.contains("is left out here"),
        )
    };
    assert_eq!(parts(1), ((3..=10).collect(), true));
    assert_eq!(parts(2), (vec![1, 2], false));
    assert_eq!(parts(3), (vec![], false));
}
