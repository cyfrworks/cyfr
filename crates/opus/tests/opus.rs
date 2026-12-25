// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Opus as another crate sees it.

use std::sync::Arc;

use arca::{AthanorTx, Lane};
use compendium::testkit::Shelf;
use opus::ops::{RunHandlers, RunStart, RunStartAnswer};
use opus::testkit::Scripted;
use opus::{Opus, RunEnd, RunState, Runs};
use prima::json::Value;
use prima::task::{BoxFuture, Token};
use prima::testkit::contracts_json;
use prima::{AdmissionEntry, Catalog, Class, Generation, PersonId, Refusal, RunId, TurnId};
use sanctum::testing::{self, AllowGate, Fences, Parts, athanor_of, people, person};
use sanctum::{Admitted, Caller, Execution, Outcome, RawCall, Repeat, Sanctum, TurnClaim};
use serde_json::json;
use serde_json::value::to_raw_value;

fn fetch(url: &str) -> serde_json::Value {
    json!({ "entry": "r:local.http", "function": "api#fetch", "input": { "url": url } })
}

/// A home whose Opus starts runs as `script` says, and answers by the Gate.
struct Home {
    sanctum: Arc<Sanctum>,
    opus: Arc<Opus>,
    script: Scripted,
    /// The turns that are open in it.
    fences: Fences,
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
        let fences = Fences::default();
        let sanctum = Arc::new(AllowGate::default().sanctum(Parts {
            catalog: opus::ops::declare(Catalog::default()),
            fences: Arc::new(fences.clone()),
            ..Parts::default()
        }));
        let compendium = Arc::new(Shelf::default().compendium(sanctum.clone()));
        Self {
            opus: Arc::new(script.opus(sanctum.clone(), compendium)),
            sanctum,
            script,
            fences,
        }
    }

    /// `f` in a transaction that holds the rows of `who`.
    async fn among<T: Send + 'static>(
        &self,
        who: PersonId,
        f: impl FnOnce(&Runs<'_>, &AthanorTx<'_, '_>) -> Result<T, Refusal> + Send + 'static,
    ) -> T {
        let opus = self.opus.clone();
        let done = self.sanctum.store().write(Lane::Normal, move |tx| {
            let grant = arca::testkit::athanor(tx, athanor_of(who));
            f(&opus.runs(), &tx.athanor(&grant))
        });
        done.await.unwrap()
    }

    /// `run.start` by `caller`, where `meanwhile` happens after the Gate let
    /// the call through and before Opus has it, whether it is the first or a
    /// repeat.
    async fn overtaken(&self, caller: &Caller, call: RawCall, meanwhile: impl Fn()) -> Class {
        let (first, repeat) = (self.opus.clone(), self.opus.clone());
        let answer = self.sanctum.gate().answer::<RunStart>(
            caller,
            call,
            |call| {
                meanwhile();
                Box::pin(async move { RunHandlers::start(&*first, call).await })
            },
            |call| {
                meanwhile();
                Box::pin(async move { RunHandlers::start_repeat(&*repeat, call).await })
            },
        );
        answer.await.map(drop).unwrap_err().class()
    }

    fn again(&self) -> impl FnOnce(Repeat<RunStart>) -> Answer {
        let opus = self.opus.clone();
        |call| Box::pin(async move { RunHandlers::start_repeat(&*opus, call).await })
    }

    /// `run.start` by `who`, as the roster has it answered.
    async fn start(&self, who: PersonId, call: RawCall) -> Outcome {
        self.start_by(&person(who), call).await
    }

    async fn start_by(&self, caller: &Caller, call: RawCall) -> Outcome {
        let opus = self.opus.clone();
        let first =
            |call| -> Answer { Box::pin(async move { RunHandlers::start(&*opus, call).await }) };
        self.started(caller, call, first).await
    }

    /// The same, with `first` in the place of Opus's own handler.
    async fn started(
        &self,
        caller: &Caller,
        call: RawCall,
        first: impl FnOnce(Admitted<RunStart>) -> Answer,
    ) -> Outcome {
        let gate = self.sanctum.gate();
        gate.answer::<RunStart>(caller, call, first, self.again())
            .await
    }
}

#[tokio::test]
async fn a_scripted_run_goes_as_the_test_says() {
    let done = RunEnd::Completed(Value::from("a page"));
    let home = Home::starting(1);
    let [me, other, _] = people().seated;
    // As a step of a turn starts one: it is known by its fence as far as the
    // run it starts.
    let (turn, fence) = (TurnId::mint(1, [1; 10]), Generation::FIRST);
    let caller = Caller::Turn(TurnClaim::new(turn, fence, me, None));
    let step = Execution::Turn { turn, fence };
    home.fences.open(me, step);
    let gate = home.sanctum.gate();
    let start = || gate.admit::<RunStart>(&caller, keyed("k1", "https://example.com"));
    let call = start().await.unwrap();
    assert_eq!(call.execution(), Some(step));
    let started = RunHandlers::start(&*home.opus, call).await;
    let RunStartAnswer::Started { run } = started.unwrap();
    assert_eq!(home.script.started()[0].function, "api#fetch");
    assert_eq!(
        home.script.started()[0].input.get("url").unwrap().as_text(),
        Some("https://example.com")
    );

    // It is among its person's runs and nobody else's, who cannot end it.
    let theirs = home.among(other, move |runs, rows| {
        runs.end(rows, run)?;
        runs.get(rows, run)
    });
    assert_eq!(theirs.await, None);
    let mine = home.among(me, move |runs, rows| runs.get(rows, run)).await;
    assert_eq!(mine.unwrap().state, RunState::Running);

    home.script.ends(run, done.clone());
    // Ending what has ended changes nothing.
    let ended = home.among(me, move |runs, rows| {
        runs.end(rows, run)?;
        runs.get(rows, run)
    });
    assert_eq!(ended.await.unwrap().state, RunState::Ended(done));

    // Past its script it starts none.
    let past = home.start(me, keyed("k2", "https://example.com")).await;
    assert_eq!(past.map(drop).unwrap_err().class(), Class::Unavailable);
}

#[tokio::test]
async fn a_run_is_ended_by_the_key_its_person_asked_for_it_under() {
    let home = Home::starting(3);
    let [me, other, _] = people().seated;
    let start = async |who, key| run(home.start(who, keyed(key, "https://example.com")).await);
    let mine = [start(me, "k1").await, start(me, "k2").await];
    let theirs = start(other, "k1").await;
    // Nobody finds another's by naming them, and one that was never asked
    // for is none.
    for (who, key) in [(other, "k1"), (me, "k3")] {
        home.among(me, move |runs, rows| runs.end_by_key(rows, who, key))
            .await;
    }
    let state = |run| home.script.view(run).unwrap().state;
    for run in [mine[0], mine[1], theirs] {
        assert_eq!(state(run), RunState::Running);
    }
    home.among(me, move |runs, rows| runs.end_by_key(rows, me, "k1"))
        .await;
    assert_eq!(state(mine[0]), RunState::Ended(RunEnd::Stopped));
    assert_eq!(state(mine[1]), RunState::Running);
    assert_eq!(state(theirs), RunState::Running);
}

#[tokio::test]
async fn opus_neither_starts_nor_answers_once_its_caller_signed_out() {
    let home = Home::starting(1);
    let me = people().seated[0];
    let call = |key| keyed(key, "https://example.com");
    let signed_out = async |key| {
        let (caller, sign_out) = testing::signed_in(me);
        let signs_out = || sign_out.cancel();
        home.overtaken(&caller.into(), call(key), signs_out).await
    };
    assert_eq!(signed_out("k1").await, Class::Unauthenticated);
    assert!(home.script.started().is_empty());
    // What the script had for it is still there for the next.
    let started = run(home.start(me, call("k2")).await);
    assert_eq!(signed_out("k2").await, Class::Unauthenticated);
    // Signed in again, they are told.
    assert_eq!(run(home.start(me, call("k2")).await), started);
    assert_eq!(home.script.started().len(), 1);
}

#[tokio::test]
async fn opus_neither_starts_nor_answers_once_the_turn_that_asked_has_ended() {
    let me = people().seated[0];
    let turn = TurnId::mint(1, [1; 10]);
    let step = |fence| Execution::Turn { turn, fence };
    let (first, second) = (Generation::FIRST, Generation::new(2).unwrap());
    let caller = Caller::Turn(TurnClaim::new(turn, first, me, None));
    for ends in [true, false] {
        let home = Home::starting(1);
        let fences = home.fences.clone();
        let over = || {
            if ends {
                fences.end(me, step(first));
            } else {
                // Its next step has begun, or another opening took it over.
                fences.open(me, step(second));
            }
        };
        let call = |key| keyed(key, "https://example.com");
        fences.open(me, step(first));
        let class = home.overtaken(&caller, call("k1"), over).await;
        assert_eq!(class, Class::Stale);
        assert!(home.script.started().is_empty());

        fences.open(me, step(first));
        let started = home.start_by(&caller, call("k2")).await;
        assert!(started.is_ok());
        let class = home.overtaken(&caller, call("k2"), over).await;
        assert_eq!(class, Class::Stale);
        assert_eq!(home.script.started().len(), 1);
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
    let caller = person(me);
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
    let (first, second) = tokio::join!(home.started(&caller, call(), slow), second);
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
    let caller = person(me);
    let stuck = |call| -> Answer {
        Box::pin(async move {
            let _ = RunHandlers::start(&*opus, call).await;
            std::future::pending().await
        })
    };
    tokio::select! {
        biased;
        _ = home.started(&caller, call(), stuck) => unreachable!("it never answers"),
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
