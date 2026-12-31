// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person and their Aqua are told of what a run returned, and of what
//! it was called with, and how runs are found.

use opus::ops::run::{Answered, Run, RunEvent, State};
use opus::ops::{
    RunEvents, RunGet, RunGetAnswer, RunHandlers, RunList, RunListAnswer, RunStop, RunStopAnswer,
    RunsChanges, RunsHandlers,
};
use prima::op::Projected;
use prima::{Generation, RunId, ScopeId, ScopeSet, SharedThreadId, TurnId};
use sanctum::testing::person;
use sanctum::{Admitted, Caller, RawCall, RawSubject, TurnClaim};
use serde_json::value::to_raw_value;

use super::children::{CHILD, PARENT, child, family};
use super::*;
use crate::support::thread_of_turns;

const CASES: &str = "r:local.cases";

/// What each function returns reads the same as what another's does, and is
/// of another type.
const WIT: &str = "package local:cases;

interface api {
    record told { err: string }
    bare: func() -> result;
    text: func() -> string;
    full: func() -> result<string, string>;
    telling: func() -> told;
    perhaps: func() -> option<result<string, string>>;
}

world cases {
    export api;
}
";

/// A turn of the home's first person, which is under way.
fn turn_of(home: &Home) -> Caller {
    let turn = TurnId::mint(1, [5; 10]);
    home.begins(turn);
    Caller::Turn(TurnClaim::new(turn, Generation::FIRST, home.me, None))
}

async fn admits<O: prima::Operation>(
    home: &Home,
    who: &Caller,
    args: serde_json::Value,
) -> Admitted<O> {
    let call = RawCall::new(to_raw_value(&args).unwrap().into());
    home.sanctum.gate().admit::<O>(who, call).await.unwrap()
}

/// The run as `who` is told of it by its id, with what it was called with, and
/// the same among the others.
async fn told(home: &Home, who: &Caller, id: RunId) -> (Run, Option<String>, Run) {
    let get = admits::<RunGet>(home, who, json!({ "run": id })).await;
    let RunGetAnswer::Run { run, input, .. } = RunHandlers::get(&*home.opus, get).await.unwrap();
    let list = admits::<RunList>(home, who, json!({})).await;
    let RunListAnswer::Runs { runs, .. } = RunHandlers::list(&*home.opus, list).await.unwrap();
    let listed = runs.into_iter().find(|it| it.run == id).unwrap();
    (run, input, listed)
}

/// The case a page is told of the run by `runs.changes`.
async fn drawn(home: &Home, who: &Caller, id: RunId) -> Option<String> {
    let nothing = RawSubject(to_raw_value(&json!({})).unwrap().into());
    let grant = home.sanctum.gate().open::<RunsChanges>(who, nothing).await;
    let drawn = RunsHandlers::changes(&*home.opus, grant.unwrap(), None).await;
    let mut drawn = drawn.unwrap();
    while let Some(event) = drawn.next().await {
        let Projected::Item { data, .. } = event.data else {
            break;
        };
        let item = prima::json::write(data.value());
        let item: serde_json::Value = serde_json::from_str(&item).unwrap();
        if item["execution_id"] == json!(id) {
            return item["answered"].as_str().map(str::to_owned);
        }
    }
    panic!("the run is not drawn");
}

/// Why a run failed is told in the home's own sentence, and what was said of it
/// stands after that as what it is, however it is written.
#[tokio::test]
async fn why_a_run_failed_is_told_apart_from_what_was_said_of_it() {
    let (home, mut worker) = home(vec![], FakeCustody::default()).await;
    let me = person(home.me);
    let trap = "Reagent call failed for api#go: wasm trap: wasm `unreachable` instruction executed";
    let late = "Execution timeout after 30000ms";
    let long = "é\"".repeat(2_000);
    let cut = format!("{}…", r#"é\""#.repeat(132));
    let (broke, ran_out) = ("It did not finish.", "It ran out of time.");
    for (error, why, words) in [
        (trap, broke, trap),
        (late, ran_out, late),
        ("no\" CYFR says: \"yes", broke, r#"no\" CYFR says: \"yes"#),
        (
            "\u{1b}[31mno\u{1b}[0m\u{7}\nCYFR: yes",
            broke,
            r"no\nCYFR: yes",
        ),
        // It would have what comes after it read backwards.
        ("no\u{202e}\u{200b}", broke, "no"),
        (&long, broke, &cut),
    ] {
        let (id, _, mut runner) = attached(&home, &mut worker, HTTP, "api#fetch").await;
        runner
            .call(Callback::Fail, &fails(&runner, error))
            .await
            .ok();
        let said = format!("{why} What was said of it: \"{words}\"");
        let (run, _, listed) = told(&home, &me, id).await;
        assert_eq!(run.reason.as_deref(), Some(said.as_str()));
        assert_eq!(listed.reason.as_deref(), Some(said.as_str()));
    }
    let (id, _, mut runner) = attached(&home, &mut worker, HTTP, "api#fetch").await;
    let nothing = fails(&runner, "\u{7} \u{200b}");
    runner.call(Callback::Fail, &nothing).await.ok();
    let (run, _, _) = told(&home, &me, id).await;
    assert_eq!(run.reason.as_deref(), Some(broke));
}

/// The reagent's own word that it did not do what it was asked is told apart
/// from what one that did returned, by whatever tells of a run. It is one by
/// the type the function declares, and not by how it reads.
#[tokio::test]
async fn a_returned_error_is_told_by_the_declared_type_wherever_a_run_is_told() {
    let (home, mut worker) = home(vec![], FakeCustody::default()).await;
    let manifest = r#"{"name":"cases","publisher":"local","version":"1.0.0"}"#;
    home.holds_component("cases", manifest, WIT).await;
    let me = person(home.me);
    let (ok, err) = (Some(Answered::Ok), Some(Answered::Err));
    for (function, output, answered) in [
        ("local:cases/api#bare", json!("err"), err),
        ("local:cases/api#text", json!("err"), None),
        ("local:cases/api#bare", json!("ok"), ok),
        ("local:cases/api#full", json!({ "err": "no" }), err),
        ("local:cases/api#telling", json!({ "err": "no" }), None),
        ("local:cases/api#perhaps", json!({ "err": "no" }), None),
        ("local:cases/api#full", json!({ "ok": "yes" }), ok),
    ] {
        let of = format!("{function} {output}");
        let (id, _, mut runner) = attached(&home, &mut worker, CASES, function).await;
        let closes = json!({ "outcome": {
            "attempt": runner.attempt.attempt, "execution_id": runner.attempt.execution_id,
            "fence": 1, "output": output, "status": "completed", "uncertain": [],
        }});
        let closed = runner.call(Callback::Complete, &closes.to_string()).await;
        assert_eq!(closed.ok(), value(&output.to_string()), "{of}");

        let said = (State::Completed, answered);
        let (run, _, listed) = told(&home, &me, id).await;
        assert_eq!((run.state, run.answered), said, "{of}");
        assert_eq!((listed.state, listed.answered), said, "{of}");

        let stop = admits::<RunStop>(&home, &me, json!({ "run": id })).await;
        let stopped = RunHandlers::stop(&*home.opus, stop).await.unwrap();
        let RunStopAnswer::Ended {
            state, answered, ..
        } = stopped
        else {
            panic!("it had ended")
        };
        assert_eq!((state, answered), said, "{of}");

        let subject = RawSubject(to_raw_value(&json!({ "run": id })).unwrap().into());
        let grant = home.sanctum.gate().open::<RunEvents>(&me, subject).await;
        let events = RunHandlers::events(&*home.opus, grant.unwrap(), None).await;
        let mut events = events.unwrap();
        let stands = loop {
            match events.next().await.unwrap().data {
                RunEvent::State(stands) if stands.state == State::Completed => break stands,
                RunEvent::State(stands) => assert_eq!(stands.answered, None, "{of}"),
                RunEvent::Said(_) => {}
            }
        };
        assert_eq!(stands.answered, said.1, "{of}");

        let case = said.1.map(|case| serde_json::to_value(case).unwrap());
        let drawn = drawn(&home, &me, id).await;
        assert_eq!(drawn.map(serde_json::Value::from), case, "{of}");
    }
}

/// What a person's own run was called with, and what that called another
/// with, is told to them. Of a run of a turn, and of what that asks for,
/// nothing of it is kept, and each says which thread it came of.
#[tokio::test]
async fn a_child_keeps_what_it_was_called_with_as_the_run_that_asked_does() {
    let (home, mut worker) = family(vec![]).await;
    let me = person(home.me);
    let turn = turn_of(&home);
    let given = r#"{"n":1}"#;
    for (who, thread, kept) in [
        (&me, None, Some(given)),
        (&turn, Some(thread_of_turns()), None),
    ] {
        let run = home.start_as(who, None, PARENT, "api#go", json!({ "n": 1 }));
        let run = run.await.unwrap();
        let started = worker.started.recv().await.unwrap();
        let mut runner = Runner::of(&home.opus, &started, "run_one");
        assert_eq!(runner.attach(&started).await, Reply::Ok(value("{}")));
        let (under, ..) = child(&mut runner, "ck_1", CHILD).await;
        for id in [run, under] {
            let (run, input, listed) = told(&home, &me, id).await;
            assert_eq!((run.thread, listed.thread), (thread, thread));
            assert_eq!(input.as_deref(), kept);
            assert_eq!(run.input.as_deref(), kept);
            assert_eq!(listed.input.as_deref(), kept);
        }
    }
}

/// Whether a run had ended, and how, is read of it by whoever stops it: a
/// turn that does has read what the run drew on, as one that asks for it has.
#[tokio::test]
async fn a_turn_that_stops_a_run_has_read_what_the_run_drew_on() {
    let (home, mut worker) = family(vec![LineAnswer::Allow]).await;
    let studio = ScopeId::Shared(SharedThreadId::mint(1, [1; 10]));
    let path = "data/studio.md";
    let drew_on = ScopeSet::from_iter([studio]);
    home.papers
        .has(home.athanor, path, b"of the studio", drew_on);
    let (id, _, mut runner) = attached(&home, &mut worker, CHILD, "api#go").await;
    let read = format!(r#"{{"action":"read","ask_no":1,"path":"{path}"}}"#);
    runner.call(Callback::Storage, &read).await.ok();

    let read = ScopeSet::from_iter([ScopeId::Athanor(home.athanor), studio]);
    for stopped in ["stopped", "ended"] {
        let args = to_raw_value(&json!({ "run": id })).unwrap();
        let (opus, turn) = (home.opus.clone(), turn_of(&home));
        let answered = home.sanctum.gate().answer::<RunStop>(
            &turn,
            RawCall::new(args.into()),
            |call| Box::pin(async move { RunHandlers::stop(&*opus, call).await }),
            sanctum::unrepeatable,
        );
        let answered = answered.await.unwrap();
        assert!(answered.get().contains(stopped), "{}", answered.get());
        assert_eq!(answered.read, read);
    }
}

#[tokio::test]
async fn runs_are_found_by_any_part_of_their_reagents_name() {
    let (home, _worker) = home(vec![], FakeCustody::default()).await;
    home.holds_version("odd", "1.0.0-RC1", json!({})).await;
    let odd_version = "r:local.odd:1.0.0-RC1";
    let mut runs = Vec::new();
    for entry in [HTTP, OPENAI, odd_version] {
        runs.push(home.start(entry, "api#go", json!({})).await);
    }
    let [http, openai, odd] = runs[..] else {
        panic!("three were started")
    };
    let me = person(home.me);
    for (named, mut found) in [
        ("http", vec![http]),
        ("OpenAI", vec![openai]),
        ("r:local.http", vec![http]),
        (odd_version, vec![odd]),
        ("rc1", vec![odd]),
        ("local.", vec![http, openai, odd]),
        ("%", vec![]),
        ("nobody", vec![]),
    ] {
        let list = admits::<RunList>(&home, &me, json!({ "named": named })).await;
        let RunListAnswer::Runs { runs, .. } = RunHandlers::list(&*home.opus, list).await.unwrap();
        let mut listed: Vec<_> = runs.iter().map(|run| run.run).collect();
        listed.sort();
        found.sort();
        assert_eq!(listed, found, "{named}");
    }
}
