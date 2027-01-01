// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A program a person's Aqua thinks with, from the turn that opens it to the
//! one that finds it gone.

use std::time::Duration;

use opus::testkit::locus::backends::{Code, Does, Operation};
use opus::testkit::programs::brain::FakeBrain;
use opus::{
    Brain, BrainAnswer, BrainAsks, BrainBlock, BrainCall, BrainFailure, BrainLeft, BrainNo,
    BrainPost, BrainPosted, BrainReply, BrainSaid, BrainSession, BrainStart, BrainStop, BrainTool,
    BrainUpdated, ProgramUser,
};
use prima::json::Members;
use prima::op::{CameTo, Operation as _};
use prima::{ScopeId, ScopeSet, SharedThreadId, ThreadId};
use sanctum::Admitted;

use super::*;

pub(super) const COMMAND: &str = "cyfr-claude-code";

pub(super) fn thinker() -> Value {
    json!({
        "program": "thinker", "way": "brain", "command": COMMAND,
        "folder": { "kept": { "megabytes": 64 } },
    })
}

pub(super) fn thread(n: u8) -> ThreadId {
    ThreadId::mint(1, [n; 10])
}

/// What a brain of the first thread is started with.
pub(super) fn starting() -> BrainStart {
    BrainStart {
        program: "thinker".to_owned(),
        thread: thread(1),
        model: None,
        effort: None,
        access: None,
        goes_on: None,
        instructions: Some("Be kind.".to_owned()),
        tools: vec![BrainTool {
            name: "files".to_owned(),
            description: "Your person's files.".to_owned(),
            parameters: Members::default(),
        }],
    }
}

/// The same, on a session the program had.
pub(super) fn going_on(session: &str, pending: &[&str]) -> BrainStart {
    let pending = pending.iter().map(|&it| it.to_owned()).collect();
    let name = session.to_owned();
    BrainStart {
        goes_on: Some(BrainSession { name, pending }),
        ..starting()
    }
}

pub(super) fn saying(id: &str, text: &str) -> BrainPost {
    BrainPost {
        id: id.to_owned(),
        content: vec![BrainBlock::Text(text.to_owned())],
        context: Vec::new(),
    }
}

/// What a brain says, for whoever compares it: the kind and the words of it.
fn told(said: &BrainSaid) -> String {
    match said {
        BrainSaid::Writes { text, .. } => format!("writes {text}"),
        BrainSaid::Said { text, .. } => format!("said {text}"),
        BrainSaid::Runs(run) => format!("runs {}", run.name),
        BrainSaid::Calls(call) => format!("calls {} as {}", call.tool, call.call),
        BrainSaid::Asks(question) => format!("asks {}", question.question),
        BrainSaid::Unasked(question) => format!("unasked {question}"),
        BrainSaid::Used(used) => format!("used {}", used.of),
        BrainSaid::Rests { answered, .. } => format!("rests after {}", answered.join(" ")),
        BrainSaid::Failed { says, .. } => format!("failed: {says}"),
        BrainSaid::NotTaken { post, why } => format!("not taken {post}: {}", why.says),
        BrainSaid::Background(on) => format!("goes on with {}", on.join(" ")),
        BrainSaid::Woke => "woke".to_owned(),
        BrainSaid::Written => "written to".to_owned(),
        BrainSaid::Over(over) => format!("over: {}", over.reason),
    }
}

pub(super) async fn hears(brain: &mut Brain) -> String {
    told(&brain.next().await.expect("it is not over"))
}

/// The end of it, whatever it says before.
pub(super) async fn over(brain: &mut Brain) -> (String, BrainLeft) {
    loop {
        if let BrainSaid::Over(over) = brain.next().await.expect("its end is told") {
            assert_eq!(brain.next().await, None);
            return (over.reason, over.left);
        }
    }
}

impl Home {
    pub(super) async fn with_brain() -> (Self, FakeBrain) {
        Self::thinking(|_| None).await
    }

    /// One whose program answers what it is told as `script` says.
    pub(super) async fn thinking(
        script: impl Fn(&Value) -> Option<Vec<Value>> + Send + Sync + 'static,
    ) -> (Self, FakeBrain) {
        let home = Self::open().await;
        let brain = FakeBrain::scripted(&home.backends, COMMAND, script);
        home.creates(&thinker()).await.unwrap();
        (home, brain)
    }

    /// The turn `n` begins, at `fence`.
    pub(super) fn turn(&self, n: u8, fence: u64) -> TurnClaim {
        self.turns.begins((n, fence), self.me, None)
    }

    pub(super) async fn thinks(
        &self,
        turn: &TurnClaim,
        start: BrainStart,
    ) -> Result<Brain, Refusal> {
        // No two things happen at one time, so that the last one is told.
        self.clock.advance_ms(1);
        self.opus.programs().brain(turn, start).await
    }

    /// A call of the person's that asks a program something: any of theirs
    /// will do.
    pub(super) async fn asking(&self) -> ProgramUser {
        let asked = Arc::new(std::sync::Mutex::new(None));
        let kept = asked.clone();
        let answered = self.sanctum.gate().answer::<ProgramList>(
            &self.who,
            raw(&json!({})),
            |call| {
                *kept.lock().unwrap() = Some(Arc::new(call));
                Box::pin(async {
                    Ok(opus::ops::ProgramListAnswer::Programs {
                        programs: Vec::new(),
                    })
                })
            },
            sanctum::unrepeatable,
        );
        answered.await.unwrap();
        let asked: Option<Arc<Admitted<ProgramList>>> = asked.lock().unwrap().take();
        ProgramUser::of_call(&asked.unwrap())
    }
}

/// A program says on what is in the scrolls its person uses, so whoever hears
/// it has read what those were written from.
#[tokio::test]
async fn a_brain_was_given_scrolls_and_says_what_those_were_written_from() {
    let home = Home::open().await;
    FakeBrain::plays(&home.backends, COMMAND);
    home.creates(&thinker()).await.unwrap();
    const SUMS: &str = "s:local.sums:1.0.0";
    home.has_scrolls(&[(SUMS, &[packs::SKILL])]).await;
    let brain = home.thinks(&home.turn(1, 1), starting()).await.unwrap();
    assert_eq!(brain.drew_on(), ScopeSet::new());
    brain.end().await;

    let from = ScopeSet::from_iter([ScopeId::Shared(SharedThreadId::mint(1, [7; 10]))]);
    let (path, text) = packs::SKILL;
    let sums = prima::EntryRef::parse(SUMS).unwrap();
    let sums = compendium::testkit::scroll(&sums, &[(path, text.as_bytes())]);
    let made = compendium::testkit::made_anew(&home.compendium, home.athanor(), sums, from.clone());
    made.await.unwrap();
    let brain = home.thinks(&home.turn(2, 1), starting()).await.unwrap();
    assert_eq!(brain.drew_on(), from);
    brain.end().await;
}

#[tokio::test]
async fn a_brain_is_opened_for_a_turn_and_goes_on_with_the_next() {
    let (home, program) = Home::with_brain().await;
    let mut brain = home.thinks(&home.turn(1, 1), starting()).await.unwrap();
    assert!(brain.began().fresh);
    assert_eq!(brain.began().session, "session-1");
    let posted = brain.post(saying("p1", "Hello.")).await;
    assert_eq!(posted, Ok(BrainPosted::Taken));
    assert!(!brain.is_at_rest());
    assert_eq!(hears(&mut brain).await, "said Hello.");
    assert_eq!(hears(&mut brain).await, "rests after p1");
    assert!(brain.is_at_rest());
    assert_eq!(brain.rest().await, None);
    // It was started with what it was to be, once.
    let started = program.heard("start");
    assert_eq!(started[0]["system"], "Be kind.");
    assert_eq!(started[0]["tools"][0]["name"], "files");
    let turn = home.turn(2, 1);
    let mut brain = home
        .thinks(&turn, going_on("session-1", &[]))
        .await
        .unwrap();
    assert!(!brain.began().fresh);
    brain.post(saying("p2", "Again.")).await.unwrap();
    assert_eq!(hears(&mut brain).await, "said Again.");
    let told: Vec<_> = program.told();
    let names: Vec<_> = told.iter().map(|it| it["t"].as_str().unwrap()).collect();
    assert_eq!(names, ["start", "work", "post", "work", "post"]);
    assert_ne!(told[1]["work"], told[3]["work"]);
    assert_eq!(home.backends.running().len(), 1);
    // One that is not done is not left to rest, and says what is not known.
    brain.next().await;
    let over = brain.end().await;
    assert_eq!(
        (&*over.reason, over.left),
        ("It was closed.", BrainLeft::default())
    );
}

/// One that rests is what the next turn has only where it was started so,
/// and on the session the turn goes on with.
#[tokio::test]
async fn a_brain_that_was_started_otherwise_is_started_anew() {
    let (home, program) = Home::with_brain().await;
    let _speaks = home.speaks();
    let mut starts = Vec::new();
    let other_model = BrainStart {
        model: Some("large".to_owned()),
        ..going_on("session-1", &[])
    };
    for start in [
        starting(),
        starting(),
        other_model,
        going_on("session-9", &[]),
        going_on("session-9", &["p7"]),
    ] {
        let turn = home.turn(1, 1);
        let mut brain = home.thinks(&turn, start).await.unwrap();
        starts.push(program.heard("start").len());
        let id = format!("p{}", starts.len());
        brain.post(saying(&id, "Hi.")).await.unwrap();
        hears(&mut brain).await;
        hears(&mut brain).await;
        assert_eq!(brain.rest().await, None);
    }
    assert_eq!(starts, [1, 2, 3, 4, 5]);
    // Each took the place of the one before it.
    home.backends.until_running(1).await;
    let pending = &program.heard("start")[4]["pending"];
    assert_eq!(*pending, json!(["p7"]));
}

/// A tool the program calls is handed over and answered once, and what it
/// asks its person is, too.
#[tokio::test]
async fn whoever_has_the_turn_answers_its_calls_and_its_questions() {
    let (home, program) = Home::thinking(|told| {
        let id = &told["id"];
        let accepted = json!({ "t": "accepted", "id": id });
        Some(match told["t"].as_str().unwrap() {
            "post" => vec![
                accepted,
                json!({ "t": "ask", "ask": "k", "name": "files", "arguments": { "list": {} } }),
                json!({ "t": "question", "question": "q", "kind": "permission", "text": "Run it?",
                    "decline": false,
                    "options": [{ "id": "yes", "label": "Yes", "is": "allow_once" }] }),
            ],
            "reply" => vec![
                accepted,
                json!({ "t": "idle", "answered": ["p"], "stop": "end_turn" }),
            ],
            _ => return None,
        })
    })
    .await;
    let mut brain = home.thinks(&home.turn(1, 1), starting()).await.unwrap();
    brain.post(saying("p", "Go.")).await.unwrap();
    let Some(BrainSaid::Calls(call)) = brain.next().await else {
        panic!("it calls a tool");
    };
    let BrainCall { call, tool, .. } = call;
    assert_eq!((&*call, &*tool), ("k", "files"));
    let Some(BrainSaid::Asks(question)) = brain.next().await else {
        panic!("it asks its person");
    };
    let BrainAsks::Leave { text, options, .. } = question.asks else {
        panic!("it asks for leave");
    };
    assert_eq!((&*text, &*options[0].id), ("Run it?", "yes"));
    let answered = brain.answer("k", "Three files.".to_owned(), false).await;
    assert_eq!(answered, Ok(BrainPosted::Taken));
    let again = brain.answer("k", "Three files.".to_owned(), false).await;
    assert_eq!(again.unwrap_err().reason.as_str(), "brain_not_waiting");
    // An answer the question does not take is not given to the program.
    let unfit = brain.reply("q", &BrainReply::Declined).await.unwrap_err();
    assert_eq!(unfit.reason.as_str(), "brain_answer_unfit");
    let replied = brain
        .reply("q", &BrainReply::Chosen("yes".to_owned()))
        .await;
    assert_eq!(replied, Ok(opus::BrainReplied::Taken));
    assert_eq!(hears(&mut brain).await, "rests after p");
    assert_eq!(program.heard("answer").len(), 1);
    assert_eq!(program.heard("reply").len(), 1);
    assert_eq!(brain.rest().await, None);
}

/// A tool nobody offered it is none its driver would pass on.
#[tokio::test]
async fn a_call_of_a_tool_it_was_not_offered_is_the_end_of_it() {
    let (home, _) = Home::thinking(|told| {
        let calls = json!({ "t": "ask", "ask": "k", "name": "vault", "arguments": {} });
        let accepted = json!({ "t": "accepted", "id": told["id"] });
        (told["t"] == "post").then(|| vec![accepted, calls])
    })
    .await;
    let mut brain = home.thinks(&home.turn(1, 1), starting()).await.unwrap();
    brain.post(saying("p", "Go.")).await.unwrap();
    let (reason, left) = over(&mut brain).await;
    assert_eq!(reason, "The program stopped before it was done.");
    assert_eq!(left.uncertain, ["p"]);
    assert_eq!(
        home.stands().await.1.unwrap(),
        "The program stopped before it was done."
    );
}

/// The program says which posts of a session it still has, and that the
/// session is gone where it is.
#[tokio::test]
async fn a_session_of_the_programs_goes_on_or_is_gone() {
    let (home, program) = Home::thinking(|told| {
        (told["t"] == "start" && !told["session"].is_null()).then(|| {
            vec![if told["session"] == "lost" {
                json!({ "t": "gone" })
            } else {
                json!({ "t": "started", "session": told["session"], "fresh": false,
                    "held": ["p1"] })
            }]
        })
    })
    .await;
    let _speaks = home.speaks();
    let turn = home.turn(1, 1);
    let brain = home.thinks(&turn, going_on("kept", &["p1", "p2"])).await;
    let brain = brain.unwrap();
    let began = brain.began();
    assert!(!began.fresh);
    assert_eq!(
        (&*began.held, &*began.uncertain),
        (&["p1".to_owned()][..], &["p2".to_owned()][..])
    );
    drop(brain);
    let brain = home.thinks(&turn, going_on("lost", &["p1"])).await.unwrap();
    let began = brain.began();
    assert!(began.fresh);
    assert_eq!(
        (&*began.session, &*began.uncertain),
        ("session-1", &["p1".to_owned()][..])
    );
    // It was asked to go on once, and then started with nothing before it.
    let starts = program.heard("start");
    assert_eq!(starts.len(), 3);
    assert_eq!(
        (&starts[2]["session"], &starts[2]["pending"]),
        (&Value::Null, &Value::Null)
    );
}

/// One the program takes only between its turns is given to it then.
#[tokio::test]
async fn a_post_the_program_takes_later_is_given_once_its_turn_is_over() {
    let turns = std::sync::atomic::AtomicU32::new(0);
    let (home, program) = Home::thinking(move |told| {
        if told["t"] != "post" {
            return None;
        }
        let nth = turns.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let id = &told["id"];
        match nth {
            0 => Some(vec![json!({ "t": "accepted", "id": id })]),
            1 => Some(vec![
                json!({ "t": "later", "id": id }),
                json!({ "t": "idle", "answered": ["p1"], "stop": "end_turn" }),
            ]),
            _ => None,
        }
    })
    .await;
    let mut brain = home.thinks(&home.turn(1, 1), starting()).await.unwrap();
    assert_eq!(
        brain.post(saying("p1", "One.")).await,
        Ok(BrainPosted::Taken)
    );
    assert_eq!(
        brain.post(saying("p2", "Two.")).await,
        Ok(BrainPosted::Later)
    );
    assert_eq!(hears(&mut brain).await, "rests after p1");
    assert!(!brain.is_at_rest());
    assert_eq!(hears(&mut brain).await, "said Two.");
    assert_eq!(hears(&mut brain).await, "rests after p2");
    let posts = program.heard("post");
    assert_eq!((posts.len(), &posts[1]), (3, &posts[2]));
}

/// What a program says for why it failed can hold what its person keeps.
#[tokio::test]
async fn a_credential_in_the_programs_own_words_is_masked() {
    let secret = "sk-ant-api03-SAMPLEONLYsampleonlySAMPLEONLYsampleonlySAMPLE";
    let (home, _) = Home::thinking(move |told| {
        let id = &told["id"];
        Some(match (told["t"].as_str().unwrap(), id.as_str()) {
            ("post", Some("p1")) => {
                let words = format!("curl -H 'Authorization: Basic {secret}' was refused.");
                vec![FakeBrain::refuses(id, "The program did not answer", &words)]
            }
            ("post", _) => vec![
                json!({ "t": "accepted", "id": id }),
                json!({ "t": "error", "type": "authentication",
                    "message": format!("Authorization: Bearer {secret}") }),
                json!({ "t": "idle", "answered": [id], "stop": "error" }),
            ],
            _ => return None,
        })
    })
    .await;
    let mut brain = home.thinks(&home.turn(1, 1), starting()).await.unwrap();
    let Ok(BrainPosted::Refused(why)) = brain.post(saying("p1", "Hi.")).await else {
        panic!("it was refused");
    };
    assert!(!why.says.contains("SAMPLE"), "{}", why.says);
    assert!(matches!(why.how, BrainNo::NotDone { .. }));
    brain.post(saying("p2", "Hi.")).await.unwrap();
    let Some(BrainSaid::Failed { kind, says }) = brain.next().await else {
        panic!("it failed");
    };
    assert_eq!(kind, BrainFailure::Authentication);
    assert!(
        says.starts_with("Authorization:") && !says.contains("SAMPLE"),
        "{says}"
    );
    let Some(BrainSaid::Rests { stop, .. }) = brain.next().await else {
        panic!("its turn is over");
    };
    assert_eq!(stop, BrainStop::Error);
}

// --- What a break leaves ---

/// The service does each of these and nobody hears it.
#[tokio::test]
async fn an_answer_that_was_lost_is_asked_for_or_told_as_not_known() {
    let (home, program) = Home::with_brain().await;
    // The same process is asked for again.
    home.backends.loses(Operation::Open);
    let turn = home.turn(1, 1);
    let mut brain = home.thinks(&turn, starting()).await.unwrap();
    assert_eq!(home.backends.running().len(), 1);
    home.backends.loses(Operation::Send);
    let no = brain.post(saying("p", "Once.")).await.unwrap_err();
    assert_eq!(no.class, Class::Uncertain);
    let (reason, left) = over(&mut brain).await;
    assert_eq!(reason, "What runs your programs stopped answering.");
    assert_eq!(left.uncertain, ["p"]);
    // Nobody says it again by itself, and it says nothing after.
    let no = brain.post(saying("p2", "Twice.")).await.unwrap_err();
    assert_eq!(no.reason.as_str(), "session_ended");
    assert_eq!(program.heard("post").len(), 1);
    assert_eq!(
        home.stands().await.1.unwrap(),
        "What runs your programs stopped answering."
    );
}

/// A post with possible delivery stays among the brain's uncertain posts.
#[tokio::test(start_paused = true)]
async fn a_brain_post_with_uncertain_delivery_is_never_retried() {
    let (home, program) = Home::with_brain().await;
    let _speaks = home.speaks();
    let mut brain = home.thinks(&home.turn(1, 1), starting()).await.unwrap();
    home.backends.refuses(Operation::Send, Code::Uncertain);
    let no = brain.post(saying("p", "Once.")).await.unwrap_err();
    assert_eq!(no.class, Class::Uncertain);
    let (_, left) = over(&mut brain).await;
    assert_eq!(left.uncertain, ["p"]);
    assert!(program.heard("post").is_empty());
}

/// The service refused it, so the program surely was not given it.
#[tokio::test(start_paused = true)]
async fn a_post_the_program_surely_was_not_given_is_given_again() {
    let (home, program) = Home::with_brain().await;
    let _speaks = home.speaks();
    let mut brain = home.thinks(&home.turn(1, 1), starting()).await.unwrap();
    home.backends.refuses(Operation::Send, Code::Unavailable);
    home.backends.refuses(Operation::Send, Code::Unavailable);
    let posted = brain.post(saying("p", "Once.")).await;
    assert_eq!(posted, Ok(BrainPosted::Later));
    assert_eq!(program.heard("post").len(), 0);
    assert_eq!(hears(&mut brain).await, "said Once.");
    assert_eq!(program.heard("post").len(), 1);
}

#[tokio::test]
async fn the_services_next_start_ends_a_brain_at_its_work() {
    let (home, program) = Home::thinking(|told| {
        (told["t"] == "post").then(|| vec![json!({ "t": "accepted", "id": told["id"] })])
    })
    .await;
    let turn = home.turn(1, 1);
    let mut brain = home.thinks(&turn, starting()).await.unwrap();
    brain.post(saying("p1", "One.")).await.unwrap();
    home.backends.starts_again();
    let (reason, left) = over(&mut brain).await;
    assert_eq!(reason, "What runs your programs started again.");
    assert_eq!(left.uncertain, ["p1"]);
    // A new one goes on with the program's own session, on the new start.
    let brain = home.thinks(&turn, going_on("session-1", &["p1"])).await;
    assert_eq!(brain.unwrap().began().uncertain, ["p1"]);
    assert_eq!(program.heard("start").len(), 2);
}

/// Whatever was open when the program's process ended is told by name.
#[tokio::test]
async fn a_brain_that_dies_says_what_nobody_answered() {
    let (home, _) = Home::thinking(|told| {
        (told["t"] == "post").then(|| {
            vec![
                json!({ "t": "accepted", "id": told["id"] }),
                json!({ "t": "ask", "ask": "k", "name": "files", "arguments": {} }),
            ]
        })
    })
    .await;
    let mut brain = home.thinks(&home.turn(1, 1), starting()).await.unwrap();
    brain.post(saying("p", "Go.")).await.unwrap();
    assert_eq!(hears(&mut brain).await, "calls files as k");
    let (process, _) = home.backends.running().remove(0);
    home.backends.has(&process, vec![Does::Exits(2)]);
    let (reason, left) = over(&mut brain).await;
    assert_eq!(reason, "It ended with status 2.");
    assert_eq!(
        (left.uncertain, left.calls),
        (vec!["p".to_owned()], vec!["k".to_owned()])
    );
}

// --- Whose it is ---

/// Only the step that has the turn is heard, in the transaction that would
/// have it said.
#[tokio::test]
async fn a_step_that_was_started_over_says_nothing_more() {
    let (home, program) = Home::with_brain().await;
    let _speaks = home.speaks();
    let mut old = home.thinks(&home.turn(1, 1), starting()).await.unwrap();
    let turn = home.turn(1, 2);
    let no = old.post(saying("p", "Late.")).await.unwrap_err();
    assert_eq!(no.class, Class::Stale);
    // The next step has a brain of its own, and the old one's is over.
    let mut new = home.thinks(&turn, starting()).await.unwrap();
    assert_eq!(over(&mut old).await.0, "It was closed.");
    new.post(saying("p", "In time.")).await.unwrap();
    assert_eq!(hears(&mut new).await, "said In time.");
    assert_eq!(program.heard("post").len(), 1);
}

#[tokio::test]
async fn a_program_that_is_changed_takes_its_brain_with_it() {
    let (home, _) = Home::with_brain().await;
    let mut brain = home.thinks(&home.turn(1, 1), starting()).await.unwrap();
    let mut changed = thinker();
    changed["seen"] = 1.into();
    changed.as_object_mut().unwrap().remove("way");
    changed["hosts"] = json!(["api.example.com"]);
    home.update(raw(&changed)).await.unwrap();
    assert_eq!(over(&mut brain).await.0, "The program was changed.");
    let no = brain.post(saying("p", "Hi.")).await.unwrap_err();
    assert_eq!(no.reason.as_str(), "session_ended");
}

/// Whoever lets go of a brain has ended it, however they did.
#[tokio::test]
async fn a_brain_nobody_holds_is_ended() {
    let (home, _) = Home::with_brain().await;
    let _speaks = home.speaks();
    let brain = home.thinks(&home.turn(1, 1), starting()).await.unwrap();
    home.backends.until_running(1).await;
    drop(brain);
    home.backends.until_running(0).await;
    assert_eq!(
        home.stands().await,
        ("ended".to_owned(), Some("It was closed.".to_owned()))
    );
}

#[tokio::test]
async fn only_a_program_that_thinks_is_a_brain_and_takes_so_many_tools() {
    let (home, _) = Home::with_brain().await;
    home.creates(&shell()).await.unwrap();
    let turn = home.turn(1, 1);
    let of = |program: &str| BrainStart {
        program: program.to_owned(),
        ..starting()
    };
    for (program, reason) in [("shell", "program_no_brain"), ("none", "program_not_found")] {
        let no = home.thinks(&turn, of(program)).await.unwrap_err();
        assert_eq!(no.reason.as_str(), reason);
    }
    let mut start = starting();
    start.tools[0].description = "x".repeat(16_385);
    let no = home.thinks(&turn, start).await.unwrap_err();
    assert_eq!(no.reason.as_str(), "brain_tools_too_large");
    assert!(home.backends.running().is_empty());
}

// --- At rest ---

/// One that rests is ended in its time, and sooner than one that has
/// something running.
#[tokio::test(start_paused = true)]
async fn a_brain_at_rest_is_ended_in_its_time() {
    const MINUTE: Duration = Duration::from_secs(60);
    let (home, _) = Home::with_brain().await;
    let _speaks = home.speaks();
    let work = TurnId::mint(1, [1; 10]).to_string();
    for (on, least, most) in [(false, 1, 4), (true, 200, 260)] {
        let turn = home.turn(1, 1);
        let mut brain = home.thinks(&turn, starting()).await.unwrap();
        brain.post(saying("p", "Hi.")).await.unwrap();
        hears(&mut brain).await;
        hears(&mut brain).await;
        let running = home.backends.until_running(1).await;
        if on {
            let lines = vec![json!({ "t": "background", "on": ["npm run dev"] })];
            FakeBrain::says(&home.backends, &running[0].0, &work, lines);
            assert_eq!(hears(&mut brain).await, "goes on with npm run dev");
            assert_eq!(brain.background(), ["npm run dev"]);
        }
        let since = tokio::time::Instant::now();
        assert_eq!(brain.rest().await, None);
        home.backends.until_running(0).await;
        let rested = since.elapsed();
        assert!(
            rested > MINUTE * least && rested < MINUTE * most,
            "{on}: {rested:?}"
        );
        assert_eq!(
            home.stands().await.1.unwrap(),
            "Nobody used it for a long time."
        );
    }
}

/// A program has so many sessions at once. A brain that only rests makes room
/// for one more, and none does that has something running: where all of them do
/// whoever asks is refused. That of another program is in nobody's way, and
/// rests on however long it has.
#[tokio::test]
async fn a_brain_at_rest_makes_room_for_one_more_of_its_program() {
    const MOST: u8 = 16;
    let (home, _) = Home::with_brain().await;
    let _speaks = home.speaks();
    let of = |n| BrainStart {
        thread: thread(n),
        ..starting()
    };
    let process_of = |n| {
        let running = home.backends.running().into_iter();
        let key = thread(n).to_string();
        let its = running.filter(|(_, it)| it.process.key == key);
        its.map(|(process, _)| process).next()
    };
    let mut dreamer = thinker();
    dreamer["program"] = json!("dreamer");
    home.creates(&dreamer).await.unwrap();
    let dreams = BrainStart {
        program: "dreamer".to_owned(),
        ..of(30)
    };
    let mut dreams = home.thinks(&home.turn(30, 1), dreams).await.unwrap();
    dreams.post(saying("p", "Hi.")).await.unwrap();
    while !hears(&mut dreams).await.starts_with("rests") {}
    assert_eq!(dreams.rest().await, None);
    // The third alone has nothing running.
    for n in 1..=MOST {
        let mut brain = home.thinks(&home.turn(n, 1), of(n)).await.unwrap();
        brain.post(saying("p", "Hi.")).await.unwrap();
        hears(&mut brain).await;
        hears(&mut brain).await;
        if n != 3 {
            let on = vec![json!({ "t": "background", "on": ["npm run dev"] })];
            FakeBrain::says(&home.backends, &process_of(n).unwrap(), "", on);
            hears(&mut brain).await;
        }
        assert_eq!(brain.rest().await, None);
    }
    let another = home.thinks(&home.turn(20, 1), of(20)).await.unwrap();
    let one_ended = home.backends.until_running(usize::from(MOST) + 1);
    let soon = tokio::time::timeout(Duration::from_secs(5), one_ended).await;
    soon.expect("one ends for another");
    assert_eq!(process_of(3), None);
    let no = home.thinks(&home.turn(21, 1), of(21)).await.unwrap_err();
    assert_eq!(no.reason.as_str(), "program_sessions_limit");
    assert_eq!(home.backends.running().len(), usize::from(MOST) + 1);
    assert!(process_of(30).is_some());
    drop(another);
}

/// Where the machine has no room the service ends what waits for its next work.
/// A brain that is at something as it rests, or comes to be, is not said to.
#[tokio::test]
async fn the_service_is_told_which_brain_only_waits() {
    let (home, _) = Home::with_brain().await;
    let _speaks = home.speaks();
    let mut brain = home.thinks(&home.turn(1, 1), starting()).await.unwrap();
    brain.post(saying("p", "Hi.")).await.unwrap();
    hears(&mut brain).await;
    hears(&mut brain).await;
    let (process, _) = home.backends.running().remove(0);
    assert_eq!(brain.rest().await, None);
    assert!(home.backends.waits(&process));
    let runs = vec![json!({ "t": "background", "on": ["npm run dev"] })];
    FakeBrain::says(&home.backends, &process, "", runs);
    let is_told = home.backends.until_at_work(&process);
    let soon = tokio::time::timeout(Duration::from_secs(5), is_told).await;
    soon.expect("it is told that it does not wait");
    let turn = home.turn(2, 1);
    let mut brain = home
        .thinks(&turn, going_on("session-1", &[]))
        .await
        .unwrap();
    brain.post(saying("p2", "Hi.")).await.unwrap();
    while hears(&mut brain).await != "rests after p2" {}
    assert_eq!(brain.background(), ["npm run dev"]);
    assert_eq!(brain.rest().await, None);
    assert!(!home.backends.waits(&process));
}

/// It began something by itself, as it rests or just before: the turn that
/// goes on with it hears of it.
#[tokio::test]
async fn a_brain_that_wakes_goes_on() {
    for rests_first in [true, false] {
        let (home, _) = Home::with_brain().await;
        let _speaks = home.speaks();
        let mut brain = home.thinks(&home.turn(1, 1), starting()).await.unwrap();
        brain.post(saying("p", "Hi.")).await.unwrap();
        hears(&mut brain).await;
        hears(&mut brain).await;
        let (process, _) = home.backends.running().remove(0);
        let woke = vec![json!({ "t": "woke" })];
        if rests_first {
            assert_eq!(brain.rest().await, None);
            FakeBrain::says(&home.backends, &process, "", woke);
        } else {
            FakeBrain::says(&home.backends, &process, "", woke);
            assert_eq!(hears(&mut brain).await, "woke");
            assert_eq!(brain.rest().await, None);
        }
        let turn = home.turn(2, 1);
        let mut brain = home
            .thinks(&turn, going_on("session-1", &[]))
            .await
            .unwrap();
        if rests_first {
            assert_eq!(hears(&mut brain).await, "woke");
        }
        assert_eq!(home.backends.running().len(), 1);
    }
}

/// What comes of a program's process, one after the other, until the next turn
/// asks for its session and has it started otherwise.
#[derive(Debug, Clone, Copy)]
enum Comes {
    /// Its turn posts this, and hears so much of what it says to that,
    Asks(&'static str, usize),
    /// answers its call `k`,
    Answers,
    /// hears that it began something by itself,
    HearsItWoke,
    /// and leaves it to rest, or ends it.
    Rests,
    Ends,
    /// The next turn goes on with it there, in the process that rests.
    GoesOn,
    /// It begins something by itself that nobody hears of,
    Wakes,
    /// says something that no turn is there for, and is over by that,
    SaysMore,
    /// or stops.
    Stops,
    /// What runs it does not know it any more,
    Lost,
    /// or is started again.
    Restarted,
}

impl Comes {
    async fn to(self, process: &str, home: &Home, brain: &mut Option<Brain>) {
        let says = |line| FakeBrain::says(&home.backends, process, "", vec![line]);
        let its = brain.as_mut();
        match self {
            Self::Asks(what, hears_of) => {
                let its = its.unwrap();
                its.post(saying("p1", what)).await.unwrap();
                for _ in 0..hears_of {
                    hears(its).await;
                }
                return;
            }
            Self::Answers => {
                let answered = its.unwrap().answer("k", "None.".to_owned(), false).await;
                assert_eq!(answered, Ok(BrainPosted::Taken));
                return;
            }
            Self::HearsItWoke => {
                says(json!({ "t": "woke" }));
                assert_eq!(hears(its.unwrap()).await, "woke");
                return;
            }
            Self::Rests => return assert_eq!(brain.take().unwrap().rest().await, None),
            Self::GoesOn => {
                let turn = home.turn(9, 1);
                let goes_on = home.thinks(&turn, going_on("session-1", &[])).await;
                *brain = Some(goes_on.unwrap());
                return assert_eq!(home.backends.running().len(), 1, "it is the same process");
            }
            Self::Ends => drop(brain.take().unwrap().end().await),
            Self::Wakes => {
                says(json!({ "t": "woke" }));
                return home.backends.until_at_work(process).await;
            }
            Self::SaysMore => says(json!({ "t": "said", "message": "m9", "text": "And this." })),
            Self::Stops => home.backends.has(process, vec![Does::Exits(0)]),
            Self::Lost => {
                home.backends.refuses(Operation::Recv, Code::UnknownSession);
                // Whoever listens asks for more once they have this.
                says(json!({ "t": "background", "on": ["npm run dev"] }));
            }
            Self::Restarted => home.backends.starts_again(),
        }
        home.until_open("thinker", 0).await;
    }
}

/// Another session of a program's may write to one that nobody listens to, and
/// its driver says so to whoever has it next. Where that process is gone by
/// then, whoever goes on with the session is told that it was not heard out:
/// also where the home cannot say, and never of one it heard to its end.
#[tokio::test]
async fn whoever_goes_on_with_a_session_is_told_where_it_was_not_heard_out() {
    use Comes::*;
    const ANSWERED: Comes = Asks("Hi.", 2);
    let cases: [(&[Comes], bool); 16] = [
        (&[ANSWERED, Rests], false),
        (&[ANSWERED, Rests, Stops], false),
        (&[ANSWERED, Rests, Wakes], true),
        (&[ANSWERED, Rests, Wakes, Stops], true),
        (&[ANSWERED, HearsItWoke, Rests, Stops], true),
        (&[ANSWERED, Rests, SaysMore], true),
        (&[ANSWERED, Rests, Lost], true),
        (&[ANSWERED, Rests, Restarted], true),
        // Before it is through with what it was asked, or while it waits for
        // what a call came to.
        (&[Asks("Hi.", 1), Ends], true),
        (&[Asks("Look.", 1), Ends], false),
        (&[ANSWERED, Rests, GoesOn, Asks("Look.", 1), Ends], false),
        // What it calls there may be for another session, which wrote to it, or
        // woke it as it rested.
        (&[Asks("Told.", 2), Ends], true),
        (
            &[ANSWERED, Rests, Wakes, GoesOn, Asks("Look.", 2), Ends],
            true,
        ),
        (&[ANSWERED, Rests, Wakes, GoesOn, ANSWERED, Ends], true),
        // It called for another then, of which its turn did not hear.
        (&[Asks("Look twice.", 2), Answers, Ends], false),
        (&[Asks("Look twice.", 1), Answers, Ends], true),
    ];
    for (comes, unheard) in cases {
        let (home, _) = Home::thinking(|told| {
            let calls =
                |ask: &str| json!({ "t": "ask", "ask": ask, "name": "files", "arguments": {} });
            let accepted = json!({ "t": "accepted", "id": told["id"] });
            match told["content"][0]["text"].as_str() {
                Some("Look.") => Some(vec![accepted, calls("k")]),
                Some("Look twice.") => Some(vec![accepted, calls("k"), calls("l")]),
                Some("Told.") => Some(vec![accepted, json!({ "t": "written" }), calls("k")]),
                _ => None,
            }
        })
        .await;
        let _speaks = home.speaks();
        let brain = home.thinks(&home.turn(1, 1), starting()).await.unwrap();
        assert!(!brain.began().unheard, "nobody had it before");
        let (process, _) = home.backends.running().remove(0);
        let mut brain = Some(brain);
        for it in comes {
            it.to(&process, &home, &mut brain).await;
        }
        let otherwise = || BrainStart {
            effort: Some("low".to_owned()),
            ..going_on("session-1", &[])
        };
        let mut brain = home.thinks(&home.turn(2, 1), otherwise()).await.unwrap();
        let began = brain.began();
        assert_eq!((began.fresh, began.unheard), (false, unheard), "{comes:?}");
        // Nobody else is told once it was heard out.
        brain.post(saying("p2", "Hi.")).await.unwrap();
        while hears(&mut brain).await != "rests after p2" {}
        assert_eq!(brain.rest().await, None);
        let turn = home.turn(3, 1);
        let next = home.thinks(&turn, otherwise()).await.unwrap();
        assert!(!next.began().unheard, "{comes:?}, and then");
    }
}

/// What a turn heard and gave back, nobody has heard: it is what it hears next,
/// and where it leaves the program before that, whoever goes on with the
/// session is told so.
#[tokio::test]
async fn what_is_given_back_to_a_brain_was_not_heard() {
    for is_heard in [true, false] {
        let (home, _) = Home::with_brain().await;
        let _speaks = home.speaks();
        let mut brain = home.thinks(&home.turn(1, 1), starting()).await.unwrap();
        brain.post(saying("p1", "Hi.")).await.unwrap();
        hears(&mut brain).await;
        let last = brain.next().await.unwrap();
        brain.unhears(last.clone());
        if is_heard {
            assert_eq!(brain.next().await, Some(last));
        }
        brain.end().await;
        let turn = home.turn(2, 1);
        let next = home.thinks(&turn, going_on("session-1", &[])).await;
        assert_eq!(next.unwrap().began().unheard, !is_heard);
    }
}

/// What a program calls before it took a word of the home's may be for another
/// session: whoever has it hears that first, and one that is left at such a call
/// was not heard out, whatever it took since.
#[tokio::test]
async fn a_call_before_a_post_was_taken_may_be_for_another_session() {
    for is_early in [true, false] {
        let (home, _) = Home::thinking(move |told| {
            let accepted = json!({ "t": "accepted", "id": told["id"] });
            let calls = json!({ "t": "ask", "ask": "k", "name": "files", "arguments": {} });
            let by = if is_early { "work" } else { "post" };
            (told["t"] == by).then(|| vec![accepted, calls])
        })
        .await;
        let _speaks = home.speaks();
        let mut brain = home.thinks(&home.turn(1, 1), starting()).await.unwrap();
        brain.post(saying("p1", "Hi.")).await.unwrap();
        if is_early {
            assert_eq!(hears(&mut brain).await, "written to");
        }
        assert_eq!(hears(&mut brain).await, "calls files as k");
        brain.end().await;
        let turn = home.turn(2, 1);
        let next = home.thinks(&turn, going_on("session-1", &[])).await;
        assert_eq!(next.unwrap().began().unheard, is_early);
    }
}

/// One whose program was never asked to begin says nothing of the session: it is
/// as it was before, heard out or not.
#[tokio::test]
async fn an_opening_that_comes_to_nothing_leaves_a_session_as_it_was() {
    for code in [Code::Capacity, Code::GuardUnavailable, Code::Internal] {
        for is_heard_out in [true, false] {
            let (home, program) = Home::with_brain().await;
            let _speaks = home.speaks();
            let mut brain = home.thinks(&home.turn(1, 1), starting()).await.unwrap();
            brain.post(saying("p1", "Hi.")).await.unwrap();
            while is_heard_out && hears(&mut brain).await != "rests after p1" {}
            brain.end().await;
            let mut opens = 0;
            for n in 2.. {
                if opens < 2 {
                    home.backends.refuses(Operation::Open, code);
                }
                let turn = home.turn(n, 1);
                let goes_on = home.thinks(&turn, going_on("session-1", &[])).await;
                home.clock.advance_ms(600_000);
                opens += 1;
                let Ok(next) = goes_on else {
                    assert_eq!(program.heard("start").len(), 1, "{code:?}: none began");
                    continue;
                };
                assert!(opens > 1, "{code:?}: it was refused first");
                assert_eq!(next.began().unheard, !is_heard_out, "{code:?}");
                break;
            }
        }
    }
}

/// Whoever is told so and does not come to go on with it has changed nothing. One
/// whose program was asked to begin and did not may have gone on with the
/// session all the same. A session that is new was written to by nobody.
#[tokio::test]
async fn a_session_that_was_not_heard_out_stays_so_until_it_is() {
    #[derive(Clone, Copy, PartialEq, Eq)]
    enum Begins {
        GoesOn,
        Anew,
        Never,
    }
    let next = Arc::new(std::sync::Mutex::new(Begins::GoesOn));
    let begins = next.clone();
    let (home, _) = Home::thinking(move |told| {
        if told["t"] != "start" {
            return None;
        }
        let says = match *begins.lock().unwrap() {
            Begins::GoesOn => return None,
            Begins::Never => json!({ "t": "ending", "why": "unrunnable" }),
            Begins::Anew if !told["session"].is_null() => json!({ "t": "gone" }),
            Begins::Anew => {
                json!({ "t": "started", "session": "session-2", "fresh": true, "held": [] })
            }
        };
        Some(vec![says])
    })
    .await;
    let _speaks = home.speaks();
    let mut brain = home.thinks(&home.turn(1, 1), starting()).await.unwrap();
    brain.post(saying("p1", "Hi.")).await.unwrap();
    while hears(&mut brain).await != "rests after p1" {}
    brain.end().await;
    for (n, (begins, began)) in (2..).zip([
        (Begins::GoesOn, Some(("session-1", false, false))),
        // That one was ended before it was asked anything.
        (Begins::GoesOn, Some(("session-1", false, true))),
        (Begins::Never, None),
        (Begins::GoesOn, Some(("session-1", false, true))),
        (Begins::Anew, Some(("session-2", true, false))),
    ]) {
        *next.lock().unwrap() = begins;
        // One that did not begin is not tried again at once.
        home.clock.advance_ms(60_000);
        let turn = home.turn(n, 1);
        let brain = home.thinks(&turn, going_on("session-1", &[])).await.ok();
        let now = brain.as_ref().map(|it| it.began().clone());
        let now = now.as_ref().map(|it| (&*it.session, it.fresh, it.unheard));
        assert_eq!(now, began, "by the turn {n}");
        if let Some(brain) = brain {
            brain.end().await;
        }
    }
}

/// While the home is closed nobody listens to what rests, for as long as what
/// runs it waits for the home.
#[tokio::test]
async fn a_brain_that_rests_as_its_home_closes_was_not_heard_out() {
    let folder = crate::support::Folder::new();
    let backends = FakeBackends::serve().await;
    let at = backends.address();
    FakeBrain::plays(&backends, COMMAND);
    let home = Home::within(&folder, backends, at.clone()).await;
    home.signs_for(&thinker(), false).await;
    let mut brain = home.thinks(&home.turn(1, 1), starting()).await.unwrap();
    brain.post(saying("p1", "Hi.")).await.unwrap();
    while hears(&mut brain).await != "rests after p1" {}
    assert_eq!(brain.rest().await, None);
    let backends = home.gives_up().await;

    let home = Home::within(&folder, backends, at).await;
    home.opus.settle().await.unwrap();
    let turn = home.turn(2, 1);
    let goes_on = home.thinks(&turn, going_on("session-1", &[]));
    assert!(goes_on.await.unwrap().began().unheard);
}

/// Whatever a program was started with that changed since is another start:
/// its person's scrolls, whom it is signed in as, and its own session.
#[tokio::test]
async fn a_brain_at_rest_is_gone_on_with_only_as_it_began() {
    let home = Home::open().await;
    let program = FakeBrain::plays(&home.backends, COMMAND);
    home.backends.plays("the-shell", || echoes);
    home.creates(&thinker()).await.unwrap();
    let _speaks = home.speaks();
    let mut brain = home.thinks(&home.turn(1, 1), starting()).await.unwrap();
    // What changes, whether it goes to rest, and how often the next turn has
    // it started anew.
    for (at, (changes, rests, starts)) in [
        ("nothing", true, 0),
        ("scrolls", true, 1),
        ("nothing", true, 0),
        ("terminal", true, 1),
        ("terminal before", false, 1),
        // It began while somebody was there, who left it since.
        ("nothing", false, 1),
        ("nothing", true, 0),
        ("session", true, 1),
        ("nothing", true, 0),
    ]
    .into_iter()
    .enumerate()
    {
        brain.post(saying(&format!("p{at}"), "Hi.")).await.unwrap();
        hears(&mut brain).await;
        hears(&mut brain).await;
        // Someone can be at the program's terminal already as it rests.
        let terminal = match changes {
            "terminal before" => Some(home.opens("thinker").await.unwrap()),
            _ => None,
        };
        assert_eq!(brain.rest().await.is_none(), rests, "{at}: {changes}");
        match changes {
            "scrolls" => {
                home.has_scrolls(&[("s:local.sums:1.0.0", &[packs::SKILL])])
                    .await
            }
            "terminal" => {
                let terminal = home.opens("thinker").await.unwrap();
                home.closes("thinker", terminal).await.unwrap();
            }
            "session" => {
                let (by, programs) = (home.asking().await, home.opus.programs());
                let forgot = programs.forgets(&by, "thinker", "session-1").await;
                assert_eq!(forgot, Ok(BrainAnswer::Answered(())));
            }
            _ => {}
        }
        let before = program.heard("start").len();
        let turn = home.turn(at as u8 + 2, 1);
        brain = home
            .thinks(&turn, going_on("session-1", &[]))
            .await
            .unwrap();
        assert_eq!(
            program.heard("start").len() - before,
            starts,
            "{at}: {changes}"
        );
        if let Some(terminal) = terminal {
            home.closes("thinker", terminal).await.unwrap();
        }
    }
}

/// Whatever a program begins with can change while a brain of it is at work,
/// and that is no brain to go on with then: it does not go to rest.
#[tokio::test]
async fn a_brain_whose_program_changed_while_it_worked_does_not_rest() {
    let (home, program) = Home::with_brain().await;
    let _speaks = home.speaks();
    let (by, programs) = (home.asking().await, home.opus.programs());
    // Somebody is at its terminal all along.
    let terminal = home.opens("thinker").await.unwrap();
    let mut brain = home.thinks(&home.turn(1, 1), starting()).await.unwrap();
    for (at, (changes, rests, starts)) in [
        ("nothing", true, 0),
        ("typing", false, 1),
        ("forgetting", false, 1),
        ("updating", false, 1),
        ("nothing", true, 0),
        // What was typed before it began can do its work only now.
        ("showing", false, 1),
        ("nothing", true, 0),
        ("typing at rest", true, 1),
    ]
    .into_iter()
    .enumerate()
    {
        let changed = async {
            match changes {
                "forgetting" => {
                    let forgot = programs.forgets(&by, "thinker", "session-1").await;
                    assert_eq!(forgot, Ok(BrainAnswer::Answered(())));
                }
                "updating" => assert!(programs.updates(&by, "thinker", 1).await.is_ok()),
                "showing" => {
                    let mut shown = home.watches("thinker", terminal, None).await.unwrap();
                    assert!(shows(&mut shown).await.contains("hello"));
                }
                "nothing" => {}
                _ => home.types("thinker", terminal, "login").await.unwrap(),
            }
        };
        let mut changed = Some(changed);
        if changes != "typing at rest" {
            changed.take().unwrap().await;
        }
        brain.post(saying(&format!("p{at}"), "Hi.")).await.unwrap();
        hears(&mut brain).await;
        hears(&mut brain).await;
        assert_eq!(brain.rest().await.is_none(), rests, "{at}: {changes}");
        if let Some(changed) = changed {
            changed.await;
        }
        let before = program.heard("start").len();
        let turn = home.turn(at as u8 + 2, 1);
        brain = home
            .thinks(&turn, going_on("session-1", &[]))
            .await
            .unwrap();
        let started = program.heard("start").len() - before;
        assert_eq!(started, starts, "{at}: {changes}");
    }
}

// --- What a program is asked once ---

#[tokio::test]
async fn a_program_is_asked_its_models_its_status_and_to_forget() {
    let (home, program) = Home::with_brain().await;
    let _speaks = home.speaks();
    let (op, programs) = (home.asking().await, home.opus.programs());
    let BrainAnswer::Answered(models) = programs.models(&op, "thinker").await.unwrap() else {
        panic!("it has models");
    };
    assert_eq!((&*models.models[0].id, models.access.len()), ("large", 1));
    let BrainAnswer::Answered(status) = programs.status(&op, "thinker").await.unwrap() else {
        panic!("it says how it stands");
    };
    assert!(status.updates && !status.installs);
    let forgot = programs.forgets(&op, "thinker", "session-1").await;
    assert_eq!(forgot, Ok(BrainAnswer::Answered(())));
    assert_eq!(program.heard("forget")[0]["session"], "session-1");
    // Each was a process of its own, and is gone.
    home.backends.until_running(0).await;
    let no = programs.models(&op, "none").await.unwrap_err();
    assert_eq!(no.reason.as_str(), "program_not_found");
}

/// What rests has the program as it was, so the next turn starts anew.
#[tokio::test]
async fn an_update_ends_what_rests_of_the_program() {
    let (home, program) = Home::with_brain().await;
    let _speaks = home.speaks();
    let mut brain = home.thinks(&home.turn(1, 1), starting()).await.unwrap();
    brain.post(saying("p", "Hi.")).await.unwrap();
    hears(&mut brain).await;
    hears(&mut brain).await;
    brain.rest().await;
    let op = home.asking().await;
    let updated = home.opus.programs().updates(&op, "thinker", 1).await;
    let changed = BrainUpdated::Changed {
        before: Some("1.2.3".to_owned()),
        now: Some("1.3.0".to_owned()),
    };
    assert_eq!(updated, Ok(BrainAnswer::Answered(changed)));
    home.backends.until_running(0).await;
    let brain = home
        .thinks(&home.turn(2, 1), going_on("session-1", &[]))
        .await;
    assert!(!brain.unwrap().began().fresh);
    assert_eq!(program.heard("start").len(), 2);
}

impl Home {
    pub(super) async fn installs(&self, program: &str, seen: u64) -> Result<Value, GateRejection> {
        let (first, again) = (self.opus.clone(), self.opus.clone());
        let answered = self.sanctum.gate().answer::<ProgramInstall>(
            &self.who,
            raw(&json!({ "program": program, "seen": seen })),
            |call| Box::pin(async move { ProgramHandlers::install(&*first, call).await }),
            |call| Box::pin(async move { again.install_repeat(call).await }),
        );
        Ok(read(answered.await?.get()))
    }
}

/// Its person has a program for thinking installed by the driver, and is told
/// what came of it. A program that no driver starts has no such thing, and
/// what they looked at is what is installed: nothing starts for a program that
/// was changed since, or that would lose it at once.
#[tokio::test]
async fn a_person_has_a_program_for_thinking_installed() {
    let (home, program) = Home::with_brain().await;
    let _speaks = home.speaks();
    let done = home.installs("thinker", 1).await.unwrap();
    let expected =
        json!({ "done": { "program": "thinker", "did": "updated", "version": "1.3.0" } });
    assert_eq!(done, expected);
    assert_eq!(program.heard("update").len(), 1);
    let mut nowhere = thinker();
    nowhere["program"] = "nowhere".into();
    nowhere["folder"] = json!({ "scratch": {} });
    home.creates(&nowhere).await.unwrap();
    home.creates(&shell()).await.unwrap();
    for (name, seen, why) in [
        ("thinker", 2, "program_changed"),
        ("nowhere", 2, "program_keeps_no_folder"),
        ("shell", 3, "program_no_brain"),
    ] {
        let no = home.installs(name, seen).await.unwrap_err();
        assert_eq!(refused(&no), (Class::Conflict, why), "{name}");
    }
    assert_eq!(program.heard("update").len(), 1);
}

/// What installs a program is its maker's. It has the folder the program
/// keeps, and nothing else that the program has of its person's.
#[tokio::test]
async fn what_installs_a_program_has_its_folder_and_nothing_else() {
    let home = Home::open().await;
    let program = FakeBrain::scripted(&home.backends, COMMAND, |_| None);
    let mut args = thinker();
    args["environment"] = json!([{ "name": "TZ", "is": { "text": "UTC" } }]);
    home.creates(&args).await.unwrap();
    let _speaks = home.speaks();
    home.installs("thinker", 1).await.unwrap();
    let op = home.asking().await;
    home.opus.programs().status(&op, "thinker").await.unwrap();
    assert_eq!(program.heard("update").len(), 1);
    let starts = program.starts();
    let [installs, asks] = &starts[..] else {
        panic!("each is a process of its own");
    };
    assert!(installs.apart && !asks.apart);
    assert!(installs.environment.is_empty() && installs.packs.is_none());
    assert_eq!(asks.environment["TZ"], "UTC");
    assert_eq!(installs.process.home_id, asks.process.home_id);
}

/// A person signs in to a program for thinking by its maker's own way, at a
/// terminal of it. Any other program has none, and it is the one they looked at
/// that they sign in to: none opens for one that was changed since, or that
/// would forget it at once.
#[tokio::test]
async fn a_program_for_thinking_is_signed_in_to_at_its_terminal() {
    let (home, _) = Home::with_brain().await;
    home.creates(&shell()).await.unwrap();
    let mut nowhere = thinker();
    nowhere["program"] = "nowhere".into();
    nowhere["folder"] = json!({ "scratch": {} });
    home.creates(&nowhere).await.unwrap();
    let signs_in = |name: &str, seen: u64, arguments: Value| {
        let open = json!({ "columns": 80, "rows": 24, "sign_in": seen, "arguments": arguments });
        raw(&json!({ "program": name, "act": { "open": open } }))
    };
    home.acts(signs_in("thinker", 1, json!([]))).await.unwrap();
    let start: Start = home.backends.running().remove(0).1;
    assert_eq!(start.argv, ["cyfr-sign-in"]);
    assert!(!start.apart);
    // A page that was loaded anew left it open. Another takes its place, and
    // whatever else is open of the program stays.
    let terminal =
        raw(&json!({ "program": "thinker", "act": { "open": { "columns": 80, "rows": 24 } } }));
    home.acts(terminal).await.unwrap();
    home.acts(signs_in("thinker", 1, json!([]))).await.unwrap();
    let left = || {
        home.backends
            .running()
            .into_iter()
            .map(|(_, start)| start.argv)
    };
    let is_ended = async {
        while left().count() > 2 {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    };
    tokio::time::timeout(Duration::from_secs(5), is_ended)
        .await
        .unwrap();
    let mut open: Vec<_> = left().collect();
    open.sort();
    assert_eq!(open, [vec![], vec!["cyfr-sign-in".to_owned()]]);
    for (name, seen, why) in [
        ("shell", 2, "program_no_brain"),
        ("thinker", 2, "program_changed"),
        ("nowhere", 3, "program_keeps_no_folder"),
    ] {
        let no = home.acts(signs_in(name, seen, json!([]))).await;
        let no = no.unwrap_err();
        assert_eq!(refused(&no), (Class::Conflict, why), "{name}");
    }
    assert_eq!(
        home.backends.running().len(),
        2,
        "and none was ended for it"
    );
    let words = signs_in("thinker", 1, json!(["--help"]));
    let no = home.acts(words).await.unwrap_err();
    assert_eq!(refused(&no).1, "program_arguments_invalid");
}

/// A program that was not installed says why in its own words, apart from why
/// that is to the home.
#[tokio::test]
async fn a_program_that_is_not_installed_says_why() {
    let (home, _) = Home::thinking(|told| {
        let refused = json!({
            "t": "refused", "id": told["id"], "reason": "Failed to fetch package information",
            "program": "available", "version": "2.1.337",
        });
        (told["t"] == "update").then(|| vec![refused])
    })
    .await;
    let _speaks = home.speaks();
    let answer = home.installs("thinker", 1).await.unwrap();
    // It failed, and left another version than there was.
    assert_eq!(answer["not_done"]["version"], "2.1.337");
    assert_eq!(answer["not_done"]["why"], "failed");
    // Its record says so too, and of one whose end nobody heard not that it was done.
    let came_to = ProgramInstall::comes_to(&serde_json::from_value(answer.clone()).unwrap());
    assert_eq!(came_to, Some(CameTo::Failed));
    assert_eq!(ProgramInstall::IF_CHANGED, None);
    let says = answer["not_done"]["says"].as_str().unwrap();
    assert_eq!(says, "Failed to fetch package information");
}

/// An update or a removal nobody heard the end of may have been done, and a
/// question never was.
#[tokio::test(start_paused = true)]
async fn a_program_that_does_not_answer_is_asked_nothing_again() {
    let (home, program) = Home::thinking(|_| Some(Vec::new())).await;
    let _speaks = home.speaks();
    let op = home.asking().await;
    let programs = home.opus.programs();
    let no = programs.models(&op, "thinker").await.unwrap_err();
    assert_eq!(no.class, Class::Timeout);
    let no = programs.updates(&op, "thinker", 1).await.unwrap_err();
    assert_eq!(no.class, Class::Uncertain);
    // It said nothing twice, which holds the next start back.
    home.clock.advance_ms(2_000);
    let no = programs.forgets(&op, "thinker", "session-1").await;
    assert_eq!(no.unwrap_err().class, Class::Uncertain);
    assert_eq!(program.told().len(), 3);
}
