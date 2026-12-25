// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Opus as another crate sees it.

use std::sync::Arc;

use arca::Lane;
use compendium::testkit::Shelf;
use opus::ops::{RunHandlers, RunStart, RunStartAnswer, RunStartArgs};
use opus::testkit::Scripted;
use opus::{Opus, RunEnd, RunState};
use prima::json::Value;
use prima::task::{BoxFuture, Token};
use prima::testkit::contracts_json;
use prima::{AdmissionEntry, Catalog, Class, Generation, PersonId, Refusal, RunId, TurnId};
use sanctum::testing::{Admittance, AllowGate, Parts, athanor_of, people, person};
use sanctum::{Admitted, Caller, Execution, Outcome, RawCall, Repeat, TurnClaim};
use serde_json::json;
use serde_json::value::to_raw_value;

fn opus(script: &Scripted) -> (Arc<sanctum::Sanctum>, Opus) {
    let sanctum = Arc::new(AllowGate::default().sanctum(Parts {
        catalog: opus::ops::declare(Catalog::default()),
        ..Parts::default()
    }));
    let compendium = Arc::new(Shelf::default().compendium(sanctum.clone()));
    let opus = script.opus(sanctum.clone(), compendium);
    (sanctum, opus)
}

fn fetch(url: &str) -> serde_json::Value {
    json!({ "entry": "r:local.http", "function": "api#fetch", "input": { "url": url } })
}

/// As a step of a turn starts one.
async fn start() -> Admitted<RunStart> {
    let (turn, fence) = (TurnId::mint(1, [1; 10]), Generation::FIRST);
    let caller = Caller::Turn(TurnClaim::new(turn, fence, people().seated[0]));
    let args: RunStartArgs = serde_json::from_value(fetch("https://example.com")).unwrap();
    let Admittance { call, .. } = AllowGate::admit::<RunStart>(&caller, &args).await;
    // The step that asked is known by its fence as far as the run it starts.
    assert_eq!(call.execution(), Some(Execution::Turn { turn, fence }));
    call
}

#[tokio::test]
async fn a_scripted_run_goes_as_the_test_says() {
    let done = RunEnd::Completed(Value::from("a page"));
    let script = Scripted::default().then(Ok(RunState::Running));
    let (sanctum, opus) = opus(&script);
    let RunStartAnswer::Started { run } = RunHandlers::start(&opus, start().await).await.unwrap();
    assert_eq!(script.started()[0].function, "api#fetch");
    assert_eq!(
        script.started()[0].input.get("url").unwrap().as_text(),
        Some("https://example.com")
    );
    assert_eq!(script.view(run).unwrap().state, RunState::Running);

    script.ends(run, done.clone());
    // Ending what has ended changes nothing.
    let opus = Arc::new(opus);
    let state = sanctum.store().write(Lane::Normal, move |tx| {
        let grant = arca::testkit::athanor(tx, athanor_of(people().seated[0]));
        let rows = tx.athanor(&grant);
        opus.runs().end(&rows, run)?;
        Ok::<_, Refusal>(opus.runs().get(&rows, run)?.map(|view| view.state))
    });
    assert_eq!(state.await, Ok(Some(RunState::Ended(done))));

    let (_, opus) = self::opus(&script);
    let past = opus.runs().start(start().await).await;
    assert_eq!(past.unwrap_err().class, Class::Unavailable);
}

/// A home whose Opus starts runs as `script` says, and answers by the Gate.
struct Home {
    sanctum: Arc<sanctum::Sanctum>,
    opus: Arc<Opus>,
    script: Scripted,
}

type Answer = BoxFuture<'static, Result<RunStartAnswer, Refusal>>;

fn keyed(key: &str, url: &str) -> RawCall {
    RawCall {
        idem: Some(key.to_owned()),
        ..RawCall::new(to_raw_value(&fetch(url)).unwrap().into())
    }
}

/// The run an answer names.
fn run(answered: Outcome) -> RunId {
    match serde_json::from_str(answered.unwrap().get()).unwrap() {
        RunStartAnswer::Started { run } => run,
    }
}

impl Home {
    /// One whose every run is on its way at once, up to `runs` of them.
    fn starting(runs: usize) -> Self {
        let script = (0..runs).fold(Scripted::default(), |script, _| {
            script.then(Ok(RunState::Running))
        });
        let (sanctum, opus) = opus(&script);
        Self {
            sanctum,
            opus: Arc::new(opus),
            script,
        }
    }

    fn again(&self) -> impl FnOnce(Repeat<RunStart>) -> Answer {
        let opus = self.opus.clone();
        |call| Box::pin(async move { RunHandlers::start_repeat(&*opus, call).await })
    }

    /// `run.start` by `who`, as the roster has it answered.
    async fn start(&self, who: PersonId, call: RawCall) -> Outcome {
        let opus = self.opus.clone();
        let first =
            |call| -> Answer { Box::pin(async move { RunHandlers::start(&*opus, call).await }) };
        self.started(who, call, first).await
    }

    /// The same, with `first` in the place of Opus's own handler.
    async fn started(
        &self,
        who: PersonId,
        call: RawCall,
        first: impl FnOnce(Admitted<RunStart>) -> Answer,
    ) -> Outcome {
        let gate = self.sanctum.gate();
        gate.answer::<RunStart>(&person(who), call, first, self.again())
            .await
    }
}

#[tokio::test]
async fn a_run_asked_for_twice_is_started_once() {
    let home = Home::starting(4);
    let [me, other, _] = people().seated;
    let call = || keyed("k1", "https://example.com");
    let mine = run(home.start(me, call()).await);
    assert_eq!(run(home.start(me, call()).await), mine);
    assert_eq!(home.script.started().len(), 1);
    // The very same call of another person starts one of their own, and
    // neither is ever told of the other's.
    let theirs = run(home.start(other, call()).await);
    assert_ne!(theirs, mine);
    assert_eq!(run(home.start(me, call()).await), mine);
    assert_eq!(run(home.start(other, call()).await), theirs);
    assert_eq!(home.script.started().len(), 2);
    // Another run under the same key is refused, and not started.
    let changed = home.start(me, keyed("k1", "https://example.org")).await;
    assert_eq!(changed.map(drop).unwrap_err().class(), Class::Conflict);
    assert_eq!(home.script.started().len(), 2);
    // Another key is another run.
    let third = run(home.start(me, keyed("k2", "https://example.com")).await);
    assert!(third != mine && third != theirs);
}

#[tokio::test]
async fn a_run_asked_for_while_it_is_being_started_is_not_started_again() {
    let home = Home::starting(2);
    let me = people().seated[0];
    let call = || keyed("k1", "https://example.com");
    let (go, held) = Token::new();
    let opus = home.opus.clone();
    let slow = |call| -> Answer {
        Box::pin(async move {
            let answer = RunHandlers::start(&*opus, call).await;
            held.cancelled().await;
            answer
        })
    };
    let second = async {
        let answered = home.start(me, call()).await;
        go.cancel();
        answered.map(drop).unwrap_err().class()
    };
    let (first, second) = tokio::join!(home.started(me, call(), slow), second);
    assert_eq!(second, Class::Unavailable);
    assert_eq!(run(home.start(me, call()).await), run(first));
    assert_eq!(home.script.started().len(), 1);
}

#[tokio::test]
async fn a_run_whose_start_was_interrupted_or_refused_is_not_started_again() {
    let home = Home::starting(2);
    let me = people().seated[0];
    let call = || keyed("k1", "https://example.com");
    let opus = home.opus.clone();
    let stuck = |call| -> Answer {
        Box::pin(async move {
            let _ = RunHandlers::start(&*opus, call).await;
            std::future::pending().await
        })
    };
    tokio::select! {
        biased;
        _ = home.started(me, call(), stuck) => unreachable!("it never answers"),
        () = async {} => {}
    }
    let again = home.start(me, call()).await.map(drop).unwrap_err();
    assert_eq!(again.class(), Class::Uncertain);
    assert_eq!(home.script.started().len(), 1);

    // One that could not be started is refused again as it was, although by
    // now it could be.
    let home = Home::starting(0);
    let no = home.start(me, call()).await.map(drop).unwrap_err();
    assert_eq!(no.class(), Class::Unavailable);
    let _able = home.script.clone().then(Ok(RunState::Running));
    assert_eq!(home.start(me, call()).await.map(drop), Err(no));
    assert!(home.script.started().is_empty());
}

#[tokio::test]
async fn every_run_a_test_starts_has_an_id_of_its_own() {
    let home = Home::starting(300);
    let mut runs = std::collections::BTreeSet::new();
    for number in 0..300 {
        let call = keyed(&format!("k{number}"), "https://example.com");
        runs.insert(run(home.start(people().seated[0], call).await).to_string());
    }
    assert_eq!(runs.len(), 300);
}

#[test]
fn host_calls_are_answered_under_the_contracts_entry() {
    let table = contracts_json("admission.json");
    let entries = table["entries"].as_array().unwrap();
    let served: Vec<_> = entries
        .iter()
        .filter(|entry| entry["served_by"] == "opus")
        .collect();
    assert_eq!(served.len(), 1);
    assert_eq!(served[0]["name"], opus::HOST_API.name());
    assert_eq!(opus::HOST_API, AdmissionEntry::HostApi);
    let route = format!("POST {}*", prima::locus::host_api::ROUTES);
    assert_eq!(served[0]["routes"], json!([route]));
}
