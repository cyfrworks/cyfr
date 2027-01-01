// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person asks of a program their Aqua thinks with before it does: how it
//! stands, and which models it has.

use std::sync::atomic::{AtomicBool, Ordering};

use opus::PROGRAMS_CHANGED;
use opus::ops::{ProgramModels, ProgramStatus};
use opus::testkit::locus::backends::Operation;
use opus::testkit::programs::brain::FakeBrain;
use sanctum::testing::lets_in;
use tokio::task::JoinSet;

use super::brain::{COMMAND, hears, saying, starting, thinker};
use super::*;
use crate::support::{Folder, signs_in};

impl Home {
    async fn asks_how(&self, program: &str) -> Result<Value, GateRejection> {
        let first = self.opus.clone();
        let answered = self.sanctum.gate().answer::<ProgramStatus>(
            &self.who,
            raw(&json!({ "program": program })),
            |call| Box::pin(async move { ProgramHandlers::status(&*first, call).await }),
            sanctum::unrepeatable,
        );
        Ok(read(answered.await?.get()))
    }

    async fn asks_which(&self, program: &str) -> Result<Value, GateRejection> {
        let first = self.opus.clone();
        let answered = self.sanctum.gate().answer::<ProgramModels>(
            &self.who,
            raw(&json!({ "program": program })),
            |call| Box::pin(async move { ProgramHandlers::models(&*first, call).await }),
            sanctum::unrepeatable,
        );
        Ok(read(answered.await?.get()))
    }
}

/// What a program answers that is asked `question`, whatever that is asked it.
fn answering(question: &'static str, answer: Value) -> impl Fn(&Value) -> Option<Vec<Value>> {
    move |told| {
        (told["t"] == question).then(|| {
            let mut answer = answer.clone();
            answer["id"] = told["id"].clone();
            vec![answer]
        })
    }
}

/// The program says how it stands, and its person is told that and no more: a word
/// for a version that is none is left out, and so is what a key in it is for.
#[tokio::test]
async fn a_person_is_told_how_their_program_stands() {
    let offers = |does: &str, mut is: Value| {
        is["installs"] = json!(does == "install");
        is["updates"] = json!(does == "update");
        is
    };
    for (says, told) in [
        (
            json!({ "program": "available", "version": "2.1.358", "account": "signed_in",
                "plan": "max", "offers": ["update"] }),
            offers(
                "update",
                json!({ "is": "available", "version": "2.1.358",
                "account": { "is": "signed_in", "plan": "max" } }),
            ),
        ),
        // It did not say how it stands with its account.
        (
            json!({ "program": "available", "version": "by bob@example.com", "offers": [] }),
            offers("nothing", json!({ "is": "available" })),
        ),
        (
            json!({ "program": "available", "version": "1.0.0", "account": "key",
                "connections": ["bob@example.com"], "offers": ["update"] }),
            offers(
                "update",
                json!({ "is": "available", "version": "1.0.0",
                "account": { "is": "key" } }),
            ),
        ),
        (
            json!({ "program": "outdated", "version": "1.0.0", "offers": ["update"] }),
            offers("update", json!({ "is": "outdated", "version": "1.0.0" })),
        ),
        (
            json!({ "program": "missing", "offers": ["install"] }),
            offers("install", json!({ "is": "missing" })),
        ),
        (
            json!({ "program": "blocked", "offers": [] }),
            offers("nothing", json!({ "is": "blocked" })),
        ),
        (
            json!({ "program": "unknown", "offers": [] }),
            offers("nothing", json!({ "is": "unknown" })),
        ),
    ] {
        let mut line = says.clone();
        line["t"] = "status".into();
        let (home, _) = Home::thinking(answering("status", line)).await;
        let _speaks = home.speaks();
        let mut expected = told;
        expected["program"] = "thinker".into();
        expected["revision"] = 1.into();
        let answer = home.asks_how("thinker").await.unwrap();
        assert_eq!(answer, json!({ "status": expected }), "{says}");
    }
}

/// Of the models a program lists its person is told those that one of their crew
/// can be set to, by the id that is set, and a name that reads in one line.
#[tokio::test]
async fn a_person_is_told_the_models_their_program_has() {
    let long = "m".repeat(121);
    let model = |id: &str, name: &str| json!({ "id": id, "name": name, "efforts": [] });
    let listed = json!({
        "t": "models", "access": [], "default": "sonnet@20250101",
        "models": [
            model("sonnet@20250101", "Sonnet"),
            model(&long, "Too long to be set"),
            model("two\nlines", "No word of its own"),
            model("of bob@example.com", "Bob's"),
            model("mini", "M\u{202e}ini\nsecond line"),
            model("nameless", "\u{200b}"),
            model("hers", "Hers, alice@example.com"),
        ],
    });
    let (home, _) = Home::thinking(answering("models", listed)).await;
    let _speaks = home.speaks();
    let answer = home.asks_which("thinker").await.unwrap();
    let is = |model: &str, name: &str| json!({ "model": model, "name": name });
    let models = [
        is("sonnet@20250101", "Sonnet"),
        is("mini", "Mini"),
        is("nameless", "nameless"),
        is("hers", "Hers, [REDACTED]"),
    ];
    let expected = json!({ "program": "thinker", "revision": 1, "models": models, "default": "sonnet@20250101" });
    assert_eq!(answer, json!({ "models": expected }));

    // One that is not among them is not named as the one it takes.
    let many: Vec<_> = (0..600).map(|n| model(&format!("m{n}"), "M")).collect();
    let listed = json!({ "t": "models", "access": [], "default": long, "models": many });
    let (home, _) = Home::thinking(answering("models", listed)).await;
    let _speaks = home.speaks();
    let answer = home.asks_which("thinker").await.unwrap();
    assert_eq!(answer["models"]["models"].as_array().unwrap().len(), 512);
    assert!(answer["models"]["default"].is_null());
}

/// Why a program did not say is told in its own words, in one line of them, and
/// with nobody's address.
#[tokio::test]
async fn a_program_that_refuses_says_why_in_its_own_words() {
    let refuses = |told: &Value| {
        let words = "bob@example.com is signed out.\nAuthorization: Bearer abc";
        Some(vec![FakeBrain::refuses(
            &told["id"],
            "It did not say",
            words,
        )])
    };
    let (home, _) = Home::thinking(refuses).await;
    let _speaks = home.speaks();
    let says = json!({ "unanswered": {
        "program": "thinker", "says": "It did not say: [REDACTED] is signed out.",
    } });
    assert_eq!(home.asks_how("thinker").await.unwrap(), says);
    assert_eq!(home.asks_which("thinker").await.unwrap(), says);
}

/// Each is asked of a program of one's own, and of one for thinking.
#[tokio::test]
async fn nobody_asks_a_program_of_somebody_elses() {
    let home = Home::live_on(FakeBackends::serve().await).await;
    let program = FakeBrain::plays(&home.backends, COMMAND);
    let _speaks = home.speaks();
    home.signs_for(&thinker(), false).await;
    home.signs_for(&shell(), false).await;
    lets_in(&home.sanctum, &bob()).await;
    let (who, me, _) = signs_in(&home.sanctum, &bob()).await;
    let theirs = home.seen_by(who, me);
    for (of, name, why) in [
        (&theirs, "thinker", (Class::NotFound, "program_not_found")),
        (&home, "none", (Class::NotFound, "program_not_found")),
        (&home, "shell", (Class::Conflict, "program_no_brain")),
    ] {
        let no = of.asks_how(name).await.unwrap_err();
        assert_eq!(refused(&no), why, "{name}");
        let no = of.asks_which(name).await.unwrap_err();
        assert_eq!(refused(&no), why, "{name}");
    }
    assert!(program.starts().is_empty());
}

/// One process answers everybody who asks the same of a program at once, and each
/// question has its own. Once anything was done to the program at its terminal it is
/// asked anew: whoever signed in is not told how it stood before.
#[tokio::test]
async fn one_process_answers_all_who_ask_a_program_the_same_at_once() {
    let (home, program) = Home::with_brain().await;
    let _speaks = home.speaks();
    let home = Arc::new(home);
    let lets_go = home.backends.holds_until(Operation::Open);
    let mut asks = JoinSet::new();
    for _ in 0..50 {
        let home = home.clone();
        asks.spawn(async move { home.asks_how("thinker").await });
    }
    home.backends.until_heard(Operation::Open).await;
    // Its person comes to its terminal while that is asked.
    home.opens("thinker").await.unwrap();
    let later = home.asks_how("thinker").await.unwrap();
    assert_eq!(program.heard("status").len(), 1);
    lets_go();
    for answer in asks.join_all().await {
        assert_eq!(answer.unwrap(), later);
    }
    assert_eq!(program.heard("status").len(), 2);
    let (how, which) = tokio::join!(home.asks_how("thinker"), home.asks_which("thinker"));
    how.unwrap();
    which.unwrap();
    assert_eq!(program.heard("status").len(), 3);
    assert_eq!(program.heard("models").len(), 1);
}

/// What was asked of a program that is changed meanwhile is answered by nobody. Asked
/// again, the one that is there now answers, and says which it is.
#[tokio::test]
async fn a_program_that_is_changed_as_it_is_asked_is_asked_again() {
    let silent = Arc::new(AtomicBool::new(true));
    let is_silent = silent.clone();
    let script = move |_: &Value| is_silent.load(Ordering::SeqCst).then(Vec::new);
    let (home, program) = Home::thinking(script).await;
    let _speaks = home.speaks();
    let changes = async {
        program.until_heard("status").await;
        silent.store(false, Ordering::SeqCst);
        let mut anew = thinker();
        anew.as_object_mut().unwrap().remove("way");
        anew["seen"] = 1.into();
        anew["environment"] = json!([{ "name": "TZ", "is": { "text": "UTC" } }]);
        home.update(raw(&anew)).await.unwrap();
    };
    let (no, ()) = tokio::join!(home.asks_how("thinker"), changes);
    assert_eq!(
        refused(&no.unwrap_err()),
        (Class::Conflict, "session_ended")
    );
    let answer = home.asks_how("thinker").await.unwrap();
    assert_eq!(answer["status"]["revision"], 2);
}

/// Whoever comes back to a long installation is told that it goes on, which the
/// program is not asked: it is not there yet. Another one starts nothing meanwhile.
/// Once it has ended the program says how it stands.
#[tokio::test]
async fn a_program_that_is_being_installed_is_said_to_be() {
    let (home, program) = Home::with_brain().await;
    let _speaks = home.speaks();
    let lets_go = home.backends.holds_until(Operation::Open);
    let while_it_goes_on = async {
        home.backends.until_heard(Operation::Open).await;
        let installing = json!({ "status": {
            "program": "thinker", "revision": 1, "is": "installing",
            "installs": false, "updates": false,
        } });
        assert_eq!(home.asks_how("thinker").await.unwrap(), installing);
        let being = (Class::Conflict, "program_being_installed");
        let no = home.asks_which("thinker").await.unwrap_err();
        assert_eq!(refused(&no), being);
        let no = home.installs("thinker", 1).await.unwrap_err();
        assert_eq!(refused(&no), being);
        lets_go();
    };
    let (done, ()) = tokio::join!(home.installs("thinker", 1), while_it_goes_on);
    assert_eq!(done.unwrap()["done"]["did"], "updated");
    assert_eq!(program.starts().len(), 1);
    let answer = home.asks_how("thinker").await.unwrap();
    assert_eq!(answer["status"]["is"], "available");
    // It can be done again then.
    home.installs("thinker", 1).await.unwrap();
    assert_eq!(program.heard("update").len(), 2);
}

/// It is this CYFR that installs a program: that goes on once it was begun, though
/// the page or the app that asked for it is closed, before its installer runs or as it
/// does. Whoever comes back finds it installed, and it was done once.
#[tokio::test]
async fn an_installation_goes_on_whoever_has_gone() {
    for (signs_out, has_begun) in [(false, false), (false, true), (true, false), (true, true)] {
        let case = format!("signed out: {signs_out}, as it ran: {has_begun}");
        let home = Arc::new(Home::live_on(FakeBackends::serve().await).await);
        let script = |told: &Value| (told["t"] == "update").then(Vec::new);
        let program = FakeBrain::scripted(&home.backends, COMMAND, script);
        home.signs_for(&thinker(), false).await;
        let _speaks = home.speaks();
        let lets_go = (!has_begun).then(|| home.backends.holds_until(Operation::Open));
        let asks = {
            let home = home.clone();
            tokio::spawn(async move { home.installs("thinker", 1).await.map(drop) })
        };
        match has_begun {
            true => program.until_heard("update").await,
            false => home.backends.until_heard(Operation::Open).await,
        }

        if signs_out {
            sanctum::testing::goes(&home.sanctum, home.me).await;
        } else {
            asks.abort();
        }
        if let Some(lets_go) = lets_go {
            lets_go();
        }
        program.until_heard("update").await;
        let (who, me, _) = signs_in(&home.sanctum, &alice()).await;
        let back = home.seen_by(who, me);
        let answer = back.asks_how("thinker").await.unwrap();
        assert_eq!(answer["status"]["is"], "installing", "{case}");

        let told = program.heard("update");
        let done = json!({ "t": "updated", "id": told[0]["id"], "change": "changed",
            "before": "1.2.3", "after": "1.3.0" });
        let (session, _) = home.backends.running().remove(0);
        let done = Does::line(&done.to_string());
        home.backends.has(&session, vec![done]);
        home.backends.until_running(0).await;
        let answer = back.asks_how("thinker").await.unwrap();
        assert_eq!(answer["status"]["is"], "available", "{case}");
        assert_eq!(program.heard("update").len(), 1, "{case}");
    }
}

/// It ends with what it is for: the program, or the person whose program it is.
#[tokio::test]
async fn an_installation_ends_with_its_program_and_with_its_person() {
    for is_the_program in [true, false] {
        let home = Home::live_on(FakeBackends::serve().await).await;
        let script = |told: &Value| (told["t"] == "update").then(Vec::new);
        let program = FakeBrain::scripted(&home.backends, COMMAND, script);
        home.signs_for(&thinker(), false).await;
        let _speaks = home.speaks();
        let goes = async {
            program.until_heard("update").await;
            if is_the_program {
                home.deletes("thinker").await.unwrap();
            } else {
                sanctum::testing::deny(&home.sanctum, home.me).await;
            }
        };
        let (no, ()) = tokio::join!(home.installs("thinker", 1), goes);
        assert!(no.is_err(), "of the program: {is_the_program}");
        home.backends.until_running(0).await;
    }
}

/// A question is no session to anybody who looks at the program: neither as it is
/// asked nor afterwards, and nothing says that the program changed. What was there
/// for its person stays listed, however often it is asked.
#[tokio::test]
async fn what_is_asked_of_a_program_is_listed_nowhere() {
    let (home, _) = Home::with_brain().await;
    let _speaks = home.speaks();
    let session = home.opens("thinker").await.unwrap();
    home.closes("thinker", session).await.unwrap();
    home.backends.until_running(0).await;
    let listed = home.lists().await;
    assert_eq!(listed[0]["ended"].as_array().unwrap().len(), 1);
    let mut changed = home.sanctum.store().signal(PROGRAMS_CHANGED);
    changed.mark_unchanged();

    let lets_go = home.backends.holds_until(Operation::Open);
    let meanwhile = async {
        home.backends.until_heard(Operation::Open).await;
        assert_eq!(home.lists().await, listed);
        lets_go();
    };
    let (answer, ()) = tokio::join!(home.asks_how("thinker"), meanwhile);
    answer.unwrap();
    for _ in 0..5 {
        home.asks_which("thinker").await.unwrap();
    }
    home.backends.until_running(0).await;
    assert_eq!(home.lists().await, listed);
    assert!(!changed.has_changed().unwrap());
}

/// Of an installation that a restart of this CYFR cut off nothing goes on. What is
/// there is the program's to say, and it is installed again like any other.
#[tokio::test]
async fn an_installation_that_a_restart_cut_off_can_be_begun_again() {
    let folder = Folder::new();
    let backends = FakeBackends::serve().await;
    let at = backends.address();
    let is_cut = Arc::new(AtomicBool::new(true));
    let cuts = is_cut.clone();
    let program = FakeBrain::scripted(&backends, COMMAND, move |told| {
        let missing = json!({ "t": "status", "id": told["id"], "program": "missing",
            "offers": ["install"] });
        match told["t"].as_str()? {
            "status" => Some(vec![missing]),
            "update" if cuts.load(Ordering::SeqCst) => Some(Vec::new()),
            _ => None,
        }
    });
    let home = Arc::new(Home::within(&folder, backends, at.clone()).await);
    home.signs_for(&thinker(), false).await;
    let speaks = home.speaks();
    let installs = {
        let home = home.clone();
        tokio::spawn(async move { home.installs("thinker", 1).await.map(drop) })
    };
    program.until_heard("update").await;
    let answer = home.asks_how("thinker").await.unwrap();
    assert_eq!(answer["status"]["is"], "installing");
    // The home's process ends, and nobody waits for anything in it.
    installs.abort();
    let _ = installs.await;
    drop(speaks);
    let home = Arc::into_inner(home).expect("nobody else has it");
    let backends = home.gives_up().await;

    is_cut.store(false, Ordering::SeqCst);
    let home = Home::within(&folder, backends, at).await;
    let _speaks = home.speaks();
    let answer = home.asks_how("thinker").await.unwrap();
    assert_eq!(answer["status"]["is"], "missing");
    assert_eq!(answer["status"]["installs"], true);
    let done = home.installs("thinker", 1).await.unwrap();
    assert_eq!(done["done"]["program"], "thinker");
}

/// One that says nothing is given up, and its process ends. Nobody is told that it is
/// not installed or not signed in.
#[tokio::test(start_paused = true)]
async fn a_program_that_says_nothing_is_given_up() {
    let (home, _) = Home::thinking(|_| Some(Vec::new())).await;
    let _speaks = home.speaks();
    let no = home.asks_how("thinker").await.unwrap_err();
    assert_eq!(refused(&no), (Class::Timeout, "brain_silent"));
    home.backends.until_running(0).await;
}

/// A CYFR whose Locus is not there says so, and asks it once it is.
#[tokio::test]
async fn nobody_is_asked_while_locus_is_away() {
    let (home, program) = Home::with_brain().await;
    let _speaks = home.speaks();
    home.backends.is_down(true);
    for no in [
        home.asks_how("thinker").await,
        home.asks_which("thinker").await,
    ] {
        let no = no.unwrap_err();
        assert_eq!(refused(&no), (Class::Unavailable, "programs_unavailable"));
    }
    assert!(program.starts().is_empty());
    home.backends.is_down(false);
    home.asks_how("thinker").await.unwrap();
}

/// What is asked once is a session of the program as any other, of which there are
/// only so many. A brain that rests makes room for it, and a terminal that somebody
/// has open does not.
#[tokio::test]
async fn a_program_with_every_session_open_is_asked_in_the_place_of_one_that_rests() {
    let (home, _) = Home::with_brain().await;
    let _speaks = home.speaks();
    let mut brain = home.thinks(&home.turn(1, 1), starting()).await.unwrap();
    brain.post(saying("p", "Hi.")).await.unwrap();
    hears(&mut brain).await;
    hears(&mut brain).await;
    brain.rest().await;
    for _ in 0..15 {
        home.opens("thinker").await.unwrap();
    }
    home.asks_how("thinker").await.unwrap();
    home.opens("thinker").await.unwrap();
    let no = home.asks_how("thinker").await.unwrap_err();
    assert_eq!(refused(&no), (Class::Conflict, "program_sessions_limit"));
}
