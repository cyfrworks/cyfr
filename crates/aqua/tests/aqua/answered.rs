// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! When each of a person's crew last answered with what it thinks with now.

use std::sync::atomic::{AtomicU64, Ordering};

use aqua::ops::thread::Unanswered;
use aqua::ops::{CrewHandlers, CrewList, CrewListAnswer, CrewSet, CrewSetAnswer};
use aqua::testkit::FIRST;
use opus::ops::{
    ProgramCreate, ProgramDelete, ProgramEmpty, ProgramFolder, ProgramHandlers, ProgramInput,
    ProgramInspect, ProgramSession, ProgramUpdate,
};
use opus::testkit::Scripted;
use opus::testkit::programs::brain::FakeBrain;
use sanctum::testing::person;
use serde_json::{Value, json};

use super::program::thinking;
use super::turns::{Home, ended, home, me, raw, says, unanswered};

/// Another key for each call.
fn key() -> String {
    static LAST: AtomicU64 = AtomicU64::new(0);
    format!("call-{}", LAST.fetch_add(1, Ordering::Relaxed))
}

/// What `$op` of a program answers `me`.
macro_rules! program {
    ($home:expr, $op:ty, $method:ident, $args:expr) => {{
        let (caller, opus) = (person(me()), $home.opus.clone());
        let answered = $home.sanctum.gate().answer::<$op>(
            &caller,
            raw(&$args, &key()),
            |call| Box::pin(async move { ProgramHandlers::$method(&*opus, call).await }),
            sanctum::unrepeatable,
        );
        serde_json::from_str::<Value>(answered.await.unwrap().get()).unwrap()
    }};
}

/// When `name` of `me`'s crew last answered with what it thinks with now.
pub(super) async fn answered(home: &Home, name: &str) -> Option<u64> {
    let (caller, list) = (person(me()), raw(&json!({}), &key()));
    let call = home.sanctum.gate().admit::<CrewList>(&caller, list).await;
    let CrewListAnswer::Crew { members, .. } = CrewHandlers::list(&*home.aqua, call.unwrap())
        .await
        .unwrap();
    let mut members = members.into_iter();
    members.find(|it| it.name == name).unwrap().answered_at
}

/// `name` of `me`'s crew is as `with` says from here on.
async fn sets(home: &Home, name: &str, seen: u64, with: Value) -> u64 {
    let mut args = json!({ "name": name, "title": format!("{name}, of the crew"), "seen": seen });
    args.as_object_mut()
        .unwrap()
        .extend(with.as_object().unwrap().clone());
    let (caller, set) = (person(me()), raw(&args, &key()));
    let call = home.sanctum.gate().admit::<CrewSet>(&caller, set).await;
    match CrewHandlers::set(&*home.aqua, call.unwrap()).await.unwrap() {
        CrewSetAnswer::Set { revision } => revision,
        CrewSetAnswer::Changed { revision } => panic!("it is at {revision}"),
    }
}

fn by(program: &str, model: Option<&str>) -> Value {
    let mut by = json!({ "name": program });
    if let Some(model) = model {
        by["model"] = model.into();
    }
    json!({ "brain": { "program": by } })
}

async fn asks(home: &Home) {
    home.say(&key(), "Hello.").await;
    home.carry().await;
}

fn thinker(name: &str) -> Value {
    json!({ "program": name, "way": "brain", "command": "cyfr-claude-code",
        "folder": { "kept": { "megabytes": 64 } } })
}

async fn empties(home: &Home) {
    let folder = program!(home, ProgramFolder, folder, json!({ "program": "thinker" }));
    let seen = &folder["folder"]["folder"];
    let args = json!({ "program": "thinker", "seen": seen });
    program!(home, ProgramEmpty, empty, args);
}

/// It is said of what thinks for one of them now, and comes back with that: of the
/// same program whichever model of its it is to take, and of one of the crew alone.
#[tokio::test]
async fn one_of_the_crew_answered_with_the_program_that_thinks_for_it_now() {
    let (home, _program, _service) = thinking(|_| None).await;
    program!(home, ProgramCreate, create, thinker("second"));
    let ada = by("thinker", None);
    sets(&home, "ada", 0, {
        let mut ada = ada;
        ada["text"] = "You are Ada.".into();
        ada
    })
    .await;
    assert_eq!(answered(&home, FIRST).await, None);

    asks(&home).await;
    let at = Some(home.sanctum.store().now().0);
    assert_eq!(answered(&home, FIRST).await, at);
    assert_eq!(answered(&home, "ada").await, None);

    for (seen, with, is) in [
        (2, by("second", None), None),
        (3, by("thinker", Some("mini")), at),
        (4, by("nobody", None), None),
        (5, by("thinker", None), at),
    ] {
        assert_eq!(sets(&home, FIRST, seen, with.clone()).await, seen + 1);
        assert_eq!(answered(&home, FIRST).await, is, "{with}");
    }
}

/// What `me` does at the terminal of their program.
async fn acts(home: &Home, act: Value) -> Value {
    let act = json!({ "program": "thinker", "act": act });
    program!(home, ProgramSession, session, act)
}

/// Whoever it was signed in as may be another once it is changed or its folder is
/// emptied: that it answered before says nothing any more, and its next answer does.
#[tokio::test]
async fn what_a_program_answered_counts_until_it_may_be_signed_in_as_another() {
    let (home, _program, _service) = thinking(|_| None).await;
    asks(&home).await;
    for what in ["emptied", "changed", "made anew"] {
        assert!(
            answered(&home, FIRST).await.is_some(),
            "before it is {what}"
        );
        let named = json!({ "program": "thinker" });
        match what {
            "emptied" => empties(&home).await,
            "changed" => {
                let is = program!(home, ProgramInspect, inspect, named);
                let args = json!({ "program": "thinker", "command": "cyfr-claude-code",
                    "folder": { "kept": { "megabytes": 128 } },
                    "seen": is["program"]["revision"] });
                program!(home, ProgramUpdate, update, args);
            }
            _ => {
                let is = program!(home, ProgramInspect, inspect, named);
                let seen = json!({ "program": "thinker", "seen": is["program"]["revision"] });
                program!(home, ProgramDelete, delete, seen);
                program!(home, ProgramCreate, create, thinker("thinker"));
            }
        }
        assert_eq!(answered(&home, FIRST).await, None, "{what}");
        asks(&home).await;
    }
    assert!(answered(&home, FIRST).await.is_some());

    // One that was asked before, and answers after, is not known to have answered as
    // it is now.
    home.say(&key(), "Hello.").await;
    empties(&home).await;
    home.carry().await;
    assert_eq!(answered(&home, FIRST).await, None);
}

/// While somebody is at its terminal they may sign out there at any moment, which
/// nobody hears of: nothing is said then, also not by an answer that came meanwhile.
/// It is said again by the first that is asked for after they left.
#[tokio::test]
async fn nothing_is_said_of_a_program_while_somebody_is_at_its_terminal() {
    let (home, _program, _service) = thinking(|_| None).await;
    asks(&home).await;
    assert!(answered(&home, FIRST).await.is_some());
    let open = json!({ "open": { "columns": 80, "rows": 24 } });
    let terminal = acts(&home, open).await["opened"]["session"].clone();
    assert_eq!(answered(&home, FIRST).await, None, "it is open");
    asks(&home).await;
    assert_eq!(answered(&home, FIRST).await, None, "it answers meanwhile");
    let typed = json!({ "program": "thinker", "session": terminal,
        "input": { "base64": "L2xvZ291dA0=" } });
    program!(home, ProgramInput, input, typed);
    assert_eq!(answered(&home, FIRST).await, None, "/logout is typed");
    acts(&home, json!({ "close": { "session": terminal } })).await;
    assert_eq!(answered(&home, FIRST).await, None, "they left");
    asks(&home).await;
    assert!(answered(&home, FIRST).await.is_some());
}

/// A program that says itself that nobody is signed in is believed: what it answered
/// before stands no more, and its next answer does. Any other failure says nothing of
/// that.
#[tokio::test]
async fn a_program_that_says_it_is_signed_out_has_not_answered_as_it_is() {
    for is_signed_out in [true, false] {
        let posts = AtomicU64::new(0);
        let script = move |told: &Value| {
            let is_second = told["t"] == "post" && posts.fetch_add(1, Ordering::SeqCst) == 1;
            is_second.then(|| {
                let mut refused = FakeBrain::refuses(&told["id"], "not done", "no");
                if is_signed_out {
                    refused["account"] = "signed_out".into();
                }
                vec![refused]
            })
        };
        let (home, _program, _service) = thinking(script).await;
        asks(&home).await;
        let at = answered(&home, FIRST).await;
        assert!(at.is_some());
        let thread = home.say(&key(), "Hello again.").await;
        home.carry().await;
        let failed = Some(Unanswered::ProgramSignedOut);
        assert_eq!(unanswered(&home, thread).await == failed, is_signed_out);
        let stands = if is_signed_out { None } else { at };
        assert_eq!(answered(&home, FIRST).await, stands, "{is_signed_out}");
        asks(&home).await;
        assert!(answered(&home, FIRST).await.is_some());
    }
}

/// A turn that came to nothing is no answer.
#[tokio::test]
async fn a_program_that_refused_has_not_answered() {
    let refuses = |told: &Value| {
        let mut refused = FakeBrain::refuses(&told["id"], "not done", "no");
        refused["account"] = "signed_out".into();
        (told["t"] == "post").then(|| vec![refused])
    };
    let (home, _program, _service) = thinking(refuses).await;
    asks(&home).await;
    assert_eq!(answered(&home, FIRST).await, None);
}

/// A model is the same by its name and by the reagent that asks it, whatever else of
/// her is changed.
#[tokio::test]
async fn one_of_the_crew_answered_with_the_model_it_thinks_with_now() {
    let home = home(Scripted::default().then(ended(&says("Ahoy."))));
    let by = |reagent: &str, model: &str| json!({ "brain": { "model": { "reagent": reagent, "model": model } } });
    let is = by("r:local.openrouter", "m-1");
    let mut seen = sets(&home, FIRST, 1, is.clone()).await;
    assert_eq!(answered(&home, FIRST).await, None);
    asks(&home).await;
    let at = answered(&home, FIRST).await;
    assert!(at.is_some());
    let mut told = is;
    told["text"] = "You are brief.".into();
    for (with, is) in [
        (by("r:local.openrouter", "m-2"), None),
        (by("r:local.openai", "m-1"), None),
        (told, at),
    ] {
        seen = sets(&home, FIRST, seen, with.clone()).await;
        assert_eq!(answered(&home, FIRST).await, is, "{with}");
    }
}
