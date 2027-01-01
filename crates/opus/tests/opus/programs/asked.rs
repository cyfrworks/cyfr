// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person asks of a program their Aqua thinks with before it does: how it
//! stands, and which models it has.

use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use opus::PROGRAMS_CHANGED;
use opus::ops::{ProgramModels, ProgramStatus};
use opus::testkit::locus::backends::Operation;
use opus::testkit::programs::brain::FakeBrain;
use sanctum::testing::lets_in;

use super::brain::{COMMAND, going_on, hears, saying, starting, thinker};
use super::*;
use crate::support::{Folder, ORIGIN, signs_in};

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

impl Home {
    /// Ends what goes on by itself, as a home that ends does, which waits for none of
    /// it for long.
    async fn ends_what_it_began(&self) {
        let began = std::mem::take(&mut *self.speaking.lock().unwrap());
        assert!(!began.is_empty(), "something goes on");
        for (cancel, goes_on) in began {
            cancel.cancel();
            let ended = tokio::time::timeout(Duration::from_secs(5), goes_on).await;
            assert_eq!(ended.expect("it ends at once").unwrap(), Exit::Done);
        }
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
        // What is no plan's name is not told for one.
        (
            json!({ "program": "available", "version": "1.0.0", "account": "signed_in",
                "plan": "Bearer fixture-only", "offers": [] }),
            offers(
                "nothing",
                json!({ "is": "available", "version": "1.0.0",
                "account": { "is": "signed_in" } }),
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

/// What its driver could install is offered only where something of it is kept.
#[tokio::test]
async fn nothing_is_offered_for_a_program_that_keeps_nothing() {
    let missing = json!({ "t": "status", "program": "missing", "offers": ["install", "update"] });
    let (home, _) = Home::thinking(answering("status", missing)).await;
    let _speaks = home.speaks();
    let mut nowhere = thinker();
    nowhere["program"] = "nowhere".into();
    nowhere["folder"] = json!({ "scratch": {} });
    home.creates(&nowhere).await.unwrap();
    for (name, is_kept) in [("thinker", true), ("nowhere", false)] {
        let status = home.asks_how(name).await.unwrap()["status"].take();
        assert_eq!(status["is"], "missing", "{name}");
        assert_eq!(status["installs"], is_kept, "{name}");
        assert_eq!(status["updates"], is_kept, "{name}");
    }
}

/// Of the models a program lists its person is told those that one of their crew
/// can be set to, by the id that is set, and a name that reads in one line. Nothing
/// of it is a credential or somebody's address, and an id that would be another once
/// it was told is not.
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
            model("two\u{2028}lines", "No word of its own"),
            model("of bob@example.com", "Bob's"),
            model("Bearer fixture-only", "No id"),
            model("\u{1b}[1mbold", "No id"),
            model("keyed", "Authorization: Bearer fixture-only"),
            model("painted", "\u{1b}[31mPainted\u{1b}[0m\u{2028}second line"),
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
        is("keyed", "Authorization: [REDACTED]"),
        is("painted", "Painted"),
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
        "program": "thinker", "why": "failed",
        "says": "It did not say: [REDACTED] is signed out.",
    } });
    assert_eq!(home.asks_how("thinker").await.unwrap(), says);
    assert_eq!(home.asks_which("thinker").await.unwrap(), says);

    // So does one that was not installed.
    let refuses = |told: &Value| {
        let words = format!(
            "{}\nbob@example.com may not have it",
            "  at a\n".repeat(2_048)
        );
        let refused = FakeBrain::refuses(&told["id"], "It failed", &words);
        (told["t"] == "update").then(|| vec![refused])
    };
    let (home, _) = Home::thinking(refuses).await;
    let _speaks = home.speaks();
    let answer = home.installs("thinker", 1).await.unwrap();
    let says = "It failed: [REDACTED] may not have it";
    assert_eq!(answer["not_done"]["says"], says);
}

/// What kind of refusal it is its driver says, and nobody reads it out of the words,
/// which are the same here.
#[tokio::test]
async fn a_refusal_keeps_its_kind() {
    for (member, is, why) in [
        ("account", "signed_out", "signed_out"),
        ("program", "missing", "missing"),
        ("program", "blocked", "blocked"),
        ("program", "outdated", "outdated"),
        ("program", "available", "failed"),
        ("why", "unsupported", "failed"),
    ] {
        let refuses = move |told: &Value| {
            let mut refused = FakeBrain::refuses(&told["id"], "It did not say", "no");
            refused[member] = is.into();
            if matches!(is, "outdated" | "available") {
                refused["version"] = "1.0.0".into();
            }
            Some(vec![refused])
        };
        let (home, _) = Home::thinking(refuses).await;
        let _speaks = home.speaks();
        let says = json!({ "unanswered": {
            "program": "thinker", "why": why, "says": "It did not say: no",
        } });
        assert_eq!(home.asks_how("thinker").await.unwrap(), says, "{is}");
        assert_eq!(home.asks_which("thinker").await.unwrap(), says, "{is}");
    }
}

/// A refusal is for whoever asked: the next of those who waited asks for themselves.
#[tokio::test]
async fn what_a_program_refuses_one_it_may_answer_the_next() {
    let has_refused = AtomicBool::new(false);
    let script = move |told: &Value| {
        let is_first = told["t"] == "status" && !has_refused.swap(true, Ordering::SeqCst);
        is_first.then(|| vec![FakeBrain::refuses(&told["id"], "It did not say", "no")])
    };
    let (home, program) = Home::thinking(script).await;
    let _speaks = home.speaks();
    let lets_go = home.backends.holds_until(Operation::Open);
    let goes = async {
        home.backends.until_heard(Operation::Open).await;
        lets_go();
    };
    let (one, other, ()) = tokio::join!(home.asks_how("thinker"), home.asks_how("thinker"), goes);
    let (one, other) = (one.unwrap(), other.unwrap());
    assert_eq!(one["unanswered"]["why"], "failed");
    assert_eq!(other["status"]["is"], "available");
    assert_eq!(program.heard("status").len(), 2);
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
    let asks = [(); 50].map(|()| {
        let home = home.clone();
        tokio::spawn(async move { home.asks_how("thinker").await })
    });
    home.backends.until_heard(Operation::Open).await;
    // Its person comes to its terminal while that is asked.
    home.opens("thinker").await.unwrap();
    let later = home.asks_how("thinker").await.unwrap();
    assert_eq!(program.heard("status").len(), 1);
    lets_go();
    for answer in asks {
        assert_eq!(answer.await.unwrap().unwrap(), later);
    }
    // What they waited for was of the program before that, so it was asked anew, by
    // one of them for all.
    assert_eq!(program.heard("status").len(), 3);
    let (how, which) = tokio::join!(home.asks_how("thinker"), home.asks_which("thinker"));
    how.unwrap();
    which.unwrap();
    assert_eq!(program.heard("status").len(), 4);
    assert_eq!(program.heard("models").len(), 1);
}

/// How a program stands as its driver's next answer, and what has it give that.
struct Stands {
    account: Arc<Mutex<&'static str>>,
    /// Whether it says nothing until it is made to.
    is_silent: Arc<AtomicBool>,
}

impl Stands {
    fn script(&self) -> impl Fn(&Value) -> Option<Vec<Value>> + Send + Sync + 'static {
        let (account, is_silent) = (self.account.clone(), self.is_silent.clone());
        move |told| {
            let account = *account.lock().unwrap();
            let says = Self::line(&told["id"], account);
            (told["t"] == "status").then(|| match is_silent.load(Ordering::SeqCst) {
                true => Vec::new(),
                false => vec![says],
            })
        }
    }

    fn line(id: &Value, account: &str) -> Value {
        json!({ "t": "status", "id": id, "program": "available", "version": "1.0.0",
            "account": account, "offers": [] })
    }

    /// The process that was asked first says now that its person is signed out.
    fn says_late(home: &Home, program: &FakeBrain, nth: usize) {
        let asked = program.heard("status")[nth]["id"].clone();
        let running = home.backends.running();
        let (session, _) = running
            .iter()
            .find(|(_, start)| start.size.is_none() && !start.apart)
            .unwrap();
        let line = Self::line(&asked, "signed_out");
        home.backends
            .has(session, vec![Does::line(&line.to_string())]);
    }
}

/// Whoever waits is told how the program stands as they are told, and not how it did
/// before somebody signed in to it or emptied its folder: it is asked anew, by all of
/// them once. Where that is overtaken too, they are told that it was changed.
#[tokio::test]
async fn nobody_is_told_how_a_program_stood_before_it_was_changed() {
    for (empties, twice) in [(false, false), (true, false), (false, true)] {
        let case = format!("emptied: {empties}, twice: {twice}");
        let stands = Stands {
            account: Arc::new(Mutex::new("signed_out")),
            is_silent: Arc::new(AtomicBool::new(true)),
        };
        let (home, program) = Home::thinking(stands.script()).await;
        let _speaks = home.speaks();
        let home = Arc::new(home);
        let changes = async || {
            if empties {
                let folder = home.keeps("thinker").await.unwrap();
                let folder = folder["folder"]["folder"].as_str().unwrap();
                home.empties("thinker", folder).await.unwrap();
            } else {
                let session = home.opens("thinker").await.unwrap();
                home.closes("thinker", session).await.unwrap();
            }
        };
        let asks = [(); 3].map(|()| {
            let home = home.clone();
            tokio::spawn(async move { home.asks_how("thinker").await })
        });
        program.until_heard("status").await;
        changes().await;
        *stands.account.lock().unwrap() = "signed_in";
        stands.is_silent.store(twice, Ordering::SeqCst);
        if !empties {
            Stands::says_late(&home, &program, 0);
        }
        if twice {
            let asked_twice = async {
                while program.heard("status").len() < 2 {
                    tokio::time::sleep(Duration::from_millis(5)).await;
                }
            };
            let asked_twice = tokio::time::timeout(Duration::from_secs(20), asked_twice).await;
            asked_twice.expect("it is asked anew");
            changes().await;
            Stands::says_late(&home, &program, 1);
        }
        for answer in asks {
            let answer = answer.await.unwrap();
            if twice {
                let why = (Class::Conflict, "program_changed");
                assert_eq!(refused(&answer.unwrap_err()), why, "{case}");
            } else {
                let answer = answer.unwrap();
                assert_eq!(answer["status"]["account"]["is"], "signed_in", "{case}");
            }
        }
        assert_eq!(program.heard("status").len(), 2, "{case}");
    }
}

/// What asks a program runs in the very folder that is installed in, and may renew its
/// sign-in there. So an installation ends each question first, and its installer begins
/// once Locus says that their processes are gone: also that of one which was asked just
/// before, and whose process is only being started. Whoever asked is told that the
/// program is being installed.
#[tokio::test]
async fn nothing_is_installed_while_a_question_runs() {
    for is_answering in [true, false] {
        let script =
            |told: &Value| matches!(told["t"].as_str()?, "status" | "models").then(Vec::new);
        let (home, program) = Home::thinking(script).await;
        let _speaks = home.speaks();
        let home = Arc::new(home);
        let opens = (!is_answering).then(|| home.backends.holds_until(Operation::Open));
        let status = {
            let home = home.clone();
            tokio::spawn(async move { home.asks_how("thinker").await })
        };
        let models = is_answering.then(|| {
            let home = home.clone();
            tokio::spawn(async move { home.asks_which("thinker").await })
        });
        if is_answering {
            program.until_heard("status").await;
            program.until_heard("models").await;
        } else {
            home.backends.until_heard(Operation::Open).await;
        }
        let asked = program.starts().len();
        let closes = home.backends.holds_until(Operation::Close);
        let installs = {
            let home = home.clone();
            tokio::spawn(async move { home.installs("thinker", 1).await })
        };
        let answer = status.await.unwrap().unwrap();
        assert_eq!(answer["status"]["is"], "installing");
        if let Some(models) = models {
            let no = models.await.unwrap().unwrap_err();
            let being = (Class::Conflict, "program_being_installed");
            assert_eq!(refused(&no), being);
        }
        if let Some(opens) = opens {
            opens();
        }
        home.backends.until_heard(Operation::Close).await;
        tokio::time::sleep(Duration::from_millis(100)).await;
        let installers = || program.starts().iter().filter(|it| it.apart).count();
        assert_eq!(installers(), 0, "it runs beside a question");
        assert!(!installs.is_finished());
        closes();
        assert_eq!(installs.await.unwrap().unwrap()["done"]["did"], "updated");
        assert_eq!(installers(), 1);
        assert!(program.starts().len() <= asked + 2);
    }
}

/// An installation that is kept waiting so has its own time for that, and begins
/// nothing after it.
#[tokio::test(start_paused = true)]
async fn an_installation_waits_for_questions_no_longer_than_it_has() {
    let script = |told: &Value| (told["t"] == "status").then(Vec::new);
    let (home, program) = Home::thinking(script).await;
    let _speaks = home.speaks();
    let home = Arc::new(home);
    let asks = {
        let home = home.clone();
        tokio::spawn(async move { home.asks_how("thinker").await.map(drop) })
    };
    program.until_heard("status").await;
    // However often it is told to, the service does not say that one is gone.
    for _ in 0..1_000 {
        home.backends.holds(Operation::Close);
    }
    let began = tokio::time::Instant::now();
    let no = home.installs("thinker", 1).await.unwrap_err();
    assert_eq!(refused(&no), (Class::Timeout, "brain_silent"));
    assert!(began.elapsed() < Duration::from_secs(20 * 60));
    assert!(program.starts().iter().all(|it| !it.apart));
    asks.await.unwrap().unwrap();
}

/// Each who waited is let in once more as they are told: one who has gone meanwhile
/// is told nothing, whoever it was asked for.
#[tokio::test]
async fn whoever_has_gone_as_they_waited_is_told_nothing() {
    let home = Home::live_on(FakeBackends::serve().await).await;
    let program = FakeBrain::plays(&home.backends, COMMAND);
    home.signs_for(&thinker(), false).await;
    let _speaks = home.speaks();
    let people = home.sanctum.people();
    let alice = alice();
    let session = sanctum::testing::signs_in(&home.sanctum, &alice, ORIGIN);
    let session = session.await.unwrap();
    let browser = people.session(&session.token, ORIGIN, prima::Ingress::Loopback);
    let other = home.seen_by(browser.await.unwrap().into(), home.me);
    let lets_go = home.backends.holds_until(Operation::Open);
    let meanwhile = async {
        home.backends.until_heard(Operation::Open).await;
        people.sign_out(&session.token, ORIGIN).await.unwrap();
        lets_go();
    };
    let (stays, gone, ()) = tokio::join!(
        home.asks_how("thinker"),
        other.asks_how("thinker"),
        meanwhile
    );
    assert_eq!(stays.unwrap()["status"]["is"], "available");
    assert!(gone.is_err());
    assert_eq!(program.heard("status").len(), 1);
}

/// What was asked of a program that is changed meanwhile is answered by nobody: the
/// one that is there now is asked, and says which it is.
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
    let (answer, ()) = tokio::join!(home.asks_how("thinker"), changes);
    assert_eq!(answer.unwrap()["status"]["revision"], 2);
    assert_eq!(program.heard("status").len(), 2);
}

/// Whoever comes back to a long installation is told that it goes on, which the
/// program is not asked: it is not there yet. Another one starts nothing meanwhile.
/// Once it has ended the program says how it stands.
#[tokio::test]
async fn a_program_that_is_being_installed_is_said_to_be() {
    let (home, program) = Home::with_brain().await;
    let _speaks = home.speaks();
    let mut anew = thinker();
    anew.as_object_mut().unwrap().remove("way");
    anew["seen"] = 1.into();
    home.update(raw(&anew)).await.unwrap();
    let lets_go = home.backends.holds_until(Operation::Open);
    let while_it_goes_on = async {
        home.backends.until_heard(Operation::Open).await;
        let installing = json!({ "status": {
            "program": "thinker", "revision": 2, "is": "installing",
            "installs": false, "updates": false,
        } });
        assert_eq!(home.asks_how("thinker").await.unwrap(), installing);
        let being = (Class::Conflict, "program_being_installed");
        let no = home.asks_which("thinker").await.unwrap_err();
        assert_eq!(refused(&no), being);
        let no = home.installs("thinker", 2).await.unwrap_err();
        assert_eq!(refused(&no), being);
        lets_go();
    };
    let (done, ()) = tokio::join!(home.installs("thinker", 2), while_it_goes_on);
    assert_eq!(done.unwrap()["done"]["did"], "updated");
    assert_eq!(program.starts().len(), 1);
    let answer = home.asks_how("thinker").await.unwrap();
    assert_eq!(answer["status"]["is"], "available");
    // It can be done again then.
    home.installs("thinker", 2).await.unwrap();
    assert_eq!(program.heard("update").len(), 2);
}

/// What installs a program writes in its folder for as long as its process is there:
/// until Locus says that it is gone nothing else of the program begins, and it is said
/// to be installed, whether or not it said by then what it did.
#[tokio::test]
async fn an_installation_goes_on_until_its_process_is_gone() {
    for answers in [true, false] {
        let script = move |told: &Value| (told["t"] == "update" && !answers).then(Vec::new);
        let (home, program) = Home::thinking(script).await;
        let _speaks = home.speaks();
        let lets_go = home.backends.holds_until(Operation::Close);
        let mut changed = home.sanctum.store().signal(PROGRAMS_CHANGED);
        let meanwhile = async {
            if !answers {
                program.until_heard("update").await;
                let installs = home.lists().await[0]["sessions"][0]["session"].clone();
                let installs = RunId::parse(installs.as_str().unwrap()).unwrap();
                home.closes("thinker", installs).await.unwrap();
            }
            home.backends.until_heard(Operation::Close).await;
            let answer = home.asks_how("thinker").await.unwrap();
            assert_eq!(answer["status"]["is"], "installing");
            let being = (Class::Conflict, "program_being_installed");
            for no in [
                home.asks_which("thinker").await.map(drop),
                home.installs("thinker", 1).await.map(drop),
                home.opens("thinker").await.map(drop),
            ] {
                assert_eq!(refused(&no.unwrap_err()), being);
            }
            let no = home.thinks(&home.turn(1, 1), starting()).await.unwrap_err();
            assert_eq!(no.reason.as_str(), being.1);
            changed.mark_unchanged();
            lets_go();
        };
        let (said, ()) = tokio::join!(home.installs("thinker", 1), meanwhile);
        assert_eq!(said.is_ok(), answers);
        // Whoever heard the end of it is not told that it goes on.
        let answer = home.asks_how("thinker").await.unwrap();
        assert_eq!(answer["status"]["is"], "available");
        assert!(changed.has_changed().unwrap());
        assert_eq!(program.heard("update").len(), 1);
        home.opens("thinker").await.unwrap();
    }
}

/// The home that ends holds nothing up for it, and its process is let go of.
#[tokio::test]
async fn an_installation_ends_with_the_home() {
    let script = |told: &Value| (told["t"] == "update").then(Vec::new);
    let (home, program) = Home::thinking(script).await;
    let _speaks = home.speaks();
    let ends = async {
        program.until_heard("update").await;
        home.ends_what_it_began().await;
    };
    let (no, ()) = tokio::join!(home.installs("thinker", 1), ends);
    assert_eq!(no.unwrap_err().class(), Class::Uncertain);
    home.backends.until_running(0).await;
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
        let is_there = async {
            while back.asks_how("thinker").await.unwrap()["status"]["is"] != "available" {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        };
        let is_there = tokio::time::timeout(Duration::from_secs(20), is_there).await;
        is_there.unwrap_or_else(|_| panic!("it is installed: {case}"));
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

/// A question takes the place of none that ended, which its person still looks at.
#[tokio::test]
async fn a_question_takes_the_place_of_no_session_that_ended() {
    let (home, _) = Home::with_brain().await;
    let _speaks = home.speaks();
    for _ in 0..4 {
        let session = home.opens("thinker").await.unwrap();
        home.closes("thinker", session).await.unwrap();
        home.backends.until_running(0).await;
    }
    let before = home.lists().await;
    assert_eq!(before[0]["ended"].as_array().unwrap().len(), 4);
    home.asks_how("thinker").await.unwrap();
    assert_eq!(home.lists().await, before);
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
    // The home ends, and nobody waits for anything in it.
    installs.abort();
    let _ = installs.await;
    home.ends_what_it_began().await;
    speaks.cancel();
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

/// Nobody waits longer for an answer than one question may take, whoever asked before
/// them and whatever holds it up: the program, or the service before it runs.
#[tokio::test(start_paused = true)]
async fn a_question_has_one_time_for_all_it_waits_for() {
    const MOST: Duration = Duration::from_secs(120);
    for opens in [true, false] {
        let (home, _) = Home::thinking(|_| Some(Vec::new())).await;
        let _speaks = home.speaks();
        if !opens {
            home.backends.holds(Operation::Open);
        }
        let asks = async |after: u64| {
            tokio::time::sleep(Duration::from_secs(after)).await;
            let began = tokio::time::Instant::now();
            let no = home.asks_how("thinker").await.unwrap_err();
            assert_eq!(refused(&no), (Class::Timeout, "brain_silent"));
            assert!(
                began.elapsed() < MOST,
                "{opens} {after}: {:?}",
                began.elapsed()
            );
        };
        tokio::join!(asks(0), asks(60));
    }
}

/// Nor does one who is asked anew with whoever asked long after them, and may wait
/// longer.
#[tokio::test]
async fn who_is_asked_anew_has_the_time_they_began_with() {
    let stands = Stands {
        account: Arc::new(Mutex::new("signed_in")),
        is_silent: Arc::new(AtomicBool::new(true)),
    };
    let (home, program) = Home::thinking(stands.script()).await;
    let _speaks = home.speaks();
    let home = Arc::new(home);
    let asks = || {
        let home = home.clone();
        tokio::spawn(async move { home.asks_how("thinker").await })
    };
    // The time goes by in steps that the leases of what runs are renewed between.
    let passes = async |seconds: u64| {
        for _ in 0..seconds / 5 {
            tokio::time::pause();
            tokio::time::advance(Duration::from_secs(5)).await;
            tokio::time::resume();
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    };
    let first = asks();
    program.until_heard("status").await;
    passes(90).await;
    let session = home.opens("thinker").await.unwrap();
    home.closes("thinker", session).await.unwrap();
    let later = asks();
    let is_asked = async {
        while program.heard("status").len() < 2 {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    };
    let is_asked = tokio::time::timeout(Duration::from_secs(20), is_asked).await;
    is_asked.expect("the second is asked");
    // The first is answered now, of the program as it was before.
    Stands::says_late(&home, &program, 0);
    tokio::time::sleep(Duration::from_millis(200)).await;
    passes(30).await;
    let silent = (Class::Timeout, "brain_silent");
    let over = tokio::time::timeout(Duration::from_secs(10), first).await;
    let over = over.expect("its time is over").unwrap();
    assert_eq!(refused(&over.unwrap_err()), silent);
    assert!(!later.is_finished(), "the other may wait on");
    passes(90).await;
    assert_eq!(refused(&later.await.unwrap().unwrap_err()), silent);
    assert_eq!(program.heard("status").len(), 2);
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

/// Nor is the key in a name that a program's models have, by the header that its
/// provider reads it in.
#[tokio::test]
async fn nobody_is_told_the_key_that_a_program_puts_in_a_name() {
    let listed = json!({ "t": "models", "access": [], "models": [
        { "id": "one", "name": "x-api-key: fixture-only", "efforts": [] },
        { "id": "x-api-key:fixture-only", "name": "Two", "efforts": [] },
    ] });
    let (home, _) = Home::thinking(answering("models", listed)).await;
    let _speaks = home.speaks();
    let answer = home.asks_which("thinker").await.unwrap();
    let models = json!([{ "model": "one", "name": "x-api-key: [REDACTED]" }]);
    assert_eq!(answer["models"]["models"], models);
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

/// Somebody at its terminal and a turn write in that folder as well, and neither is
/// ended for an installation: it is refused, also where theirs is only being opened,
/// and says what helps. What was asked of the program goes on then.
#[tokio::test]
async fn nothing_is_installed_while_a_program_is_in_use() {
    for (is_terminal, is_open) in [(true, true), (true, false), (false, true), (false, false)] {
        let case = format!("terminal: {is_terminal}, open: {is_open}");
        let (home, program) = Home::with_brain().await;
        let _speaks = home.speaks();
        let home = Arc::new(home);
        let lets_go = (!is_open).then(|| home.backends.holds_until(Operation::Open));
        let uses = {
            let home = home.clone();
            tokio::spawn(async move {
                if is_terminal {
                    (Some(home.opens("thinker").await.unwrap()), None)
                } else {
                    let brain = home.thinks(&home.turn(1, 1), starting()).await;
                    (None, Some(brain.unwrap()))
                }
            })
        };
        let in_use = async || {
            let no = home.installs("thinker", 1).await.unwrap_err();
            assert_eq!(refused(&no), (Class::Conflict, "program_in_use"), "{case}");
            let says = no.refusal().message.to_string();
            let what = match is_terminal {
                true => "Its terminal is open. End it first.",
                false => "An Aqua is answering with it. Try again when it’s done.",
            };
            assert_eq!(says, what, "{case}");
        };
        if let Some(lets_go) = lets_go {
            home.backends.until_heard(Operation::Open).await;
            in_use().await;
            lets_go();
        }
        let used = uses.await.unwrap();
        in_use().await;
        assert!(program.heard("update").is_empty(), "{case}");
        // It is there still, and can be used.
        match used {
            (Some(terminal), _) => {
                home.types("thinker", terminal, "ls\n").await.unwrap();
                home.closes("thinker", terminal).await.unwrap();
            }
            (_, Some(mut brain)) => {
                brain.post(saying("p", "Hi.")).await.unwrap();
                hears(&mut brain).await;
                hears(&mut brain).await;
                brain.rest().await;
            }
            _ => unreachable!("it was one of the two"),
        }
        // What rests is no use of it: that is ended, and the installer is alone there.
        home.installs("thinker", 1).await.unwrap();
        let starts = program.starts();
        let installer = starts.iter().position(|it| it.apart).unwrap();
        assert_eq!(installer, starts.len() - 1, "{case}");
        home.backends.until_running(0).await;
    }
}

/// What rests is ended for it, and a question with that, and its installer begins once
/// Locus says that both are gone.
#[tokio::test]
async fn what_rests_is_gone_before_a_program_is_installed() {
    let script = |told: &Value| (told["t"] == "status").then(Vec::new);
    let (home, program) = Home::thinking(script).await;
    let _speaks = home.speaks();
    let home = Arc::new(home);
    let mut brain = home.thinks(&home.turn(1, 1), starting()).await.unwrap();
    brain.post(saying("p", "Hi.")).await.unwrap();
    hears(&mut brain).await;
    hears(&mut brain).await;
    brain.rest().await;
    let asks = {
        let home = home.clone();
        tokio::spawn(async move { home.asks_how("thinker").await })
    };
    program.until_heard("status").await;
    home.backends.until_running(2).await;
    let closes = home.backends.holds_until(Operation::Close);
    let installs = {
        let home = home.clone();
        tokio::spawn(async move { home.installs("thinker", 1).await })
    };
    home.backends.until_heard(Operation::Close).await;
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert!(program.starts().iter().all(|it| !it.apart));
    closes();
    assert_eq!(installs.await.unwrap().unwrap()["done"]["did"], "updated");
    let answer = asks.await.unwrap().unwrap();
    assert_eq!(answer["status"]["is"], "installing");
    // The next turn has what is there now.
    let turn = home.turn(2, 1);
    let next = home.thinks(&turn, going_on("session-1", &[])).await;
    next.unwrap();
}

/// A session that is over is there still until its process is gone: an installer waits
/// for that of a terminal that was left just before, and of a brain that rested, where
/// nobody asked the program anything.
#[tokio::test]
async fn an_installer_waits_for_what_is_only_just_ending() {
    for is_terminal in [true, false] {
        let (home, program) = Home::with_brain().await;
        let _speaks = home.speaks();
        let home = Arc::new(home);
        let closes = if is_terminal {
            let terminal = home.opens("thinker").await.unwrap();
            let closes = home.backends.holds_until(Operation::Close);
            home.closes("thinker", terminal).await.unwrap();
            closes
        } else {
            let mut brain = home.thinks(&home.turn(1, 1), starting()).await.unwrap();
            brain.post(saying("p", "Hi.")).await.unwrap();
            hears(&mut brain).await;
            hears(&mut brain).await;
            brain.rest().await;
            home.backends.holds_until(Operation::Close)
        };
        let installs = {
            let home = home.clone();
            tokio::spawn(async move { home.installs("thinker", 1).await })
        };
        home.backends.until_heard(Operation::Close).await;
        tokio::time::sleep(Duration::from_millis(200)).await;
        let installers = || program.starts().iter().filter(|it| it.apart).count();
        assert_eq!(installers(), 0, "terminal: {is_terminal}");
        closes();
        installs.await.unwrap().unwrap();
        assert_eq!(installers(), 1, "terminal: {is_terminal}");
    }
}

/// Whoever calls an installation off that waits for a question to be gone is heard at
/// once.
#[tokio::test]
async fn an_installation_that_is_called_off_as_it_waits_is_over() {
    let script = |told: &Value| (told["t"] == "status").then(Vec::new);
    let (home, program) = Home::thinking(script).await;
    let _speaks = home.speaks();
    let home = Arc::new(home);
    let asks = {
        let home = home.clone();
        tokio::spawn(async move { home.asks_how("thinker").await.map(drop) })
    };
    program.until_heard("status").await;
    for _ in 0..100 {
        home.backends.holds(Operation::Close);
    }
    let installs = {
        let home = home.clone();
        tokio::spawn(async move { home.installs("thinker", 1).await })
    };
    home.backends.until_heard(Operation::Close).await;
    let listed = home.lists().await[0]["sessions"][0]["session"].clone();
    let listed = RunId::parse(listed.as_str().unwrap()).unwrap();
    home.closes("thinker", listed).await.unwrap();
    let over = tokio::time::timeout(Duration::from_secs(5), installs).await;
    let no = over.expect("it is over at once").unwrap().unwrap_err();
    assert_eq!(refused(&no), (Class::Conflict, "session_ended"));
    assert!(program.starts().iter().all(|it| !it.apart));
    asks.abort();
}
