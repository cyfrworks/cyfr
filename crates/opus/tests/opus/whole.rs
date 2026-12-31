// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The Locus another crate's tests have a home on (`testkit::FakeLocus`):
//! each run does what was said of its reagent and ends so, and the programs
//! and the builds of that home are at the same one.

#[path = "whole/homes.rs"]
mod homes;
#[path = "whole/placed.rs"]
mod placed;

use std::sync::Arc;
use std::time::Duration;

use arca::Lane;
use compendium::{Compendium, Shipped};
use opus::ops::{
    ProgramCreate, ProgramHandlers, ProgramSession, RunGet, RunHandlers, RunStart, RunStartAnswer,
};
use opus::testkit::FakeLocus;
use opus::testkit::locus::backends::{Does, Heard};
use opus::testkit::locus::homes::home;
use opus::testkit::locus::worker::value;
use opus::{Opus, RunEnd, RunState};
use prima::json::{self, Value};
use prima::locus::host_api::{BoundaryRefusal, Callback};
use prima::testkit::{text, vectors};
use prima::{Catalog, HomeId, Operation, PersonId, RunId};
use sanctum::testing::{
    Inline, LineAnswer, NoQuota, Outside, Parts, athanor_of, lines, people, person,
};
use sanctum::{RawCall, Sanctum, unrepeatable};
use serde_json::json;
use serde_json::value::to_raw_value;
use tokio::sync::mpsc;

use crate::support::{RunFences, seed};

const HTTP: &str = "r:local.http";

/// A home on a Locus a test plays, as a test of another crate opens one.
struct Home {
    sanctum: Arc<Sanctum>,
    opus: Arc<Opus>,
    tasks: Arc<Inline>,
    me: PersonId,
}

fn call(args: &serde_json::Value) -> RawCall {
    RawCall::new(to_raw_value(args).unwrap().into())
}

impl Home {
    async fn on(locus: &FakeLocus) -> Self {
        Self::of(home(), locus).await
    }

    /// The home `id`, which its Locus has.
    async fn of(id: HomeId, locus: &FakeLocus) -> Self {
        let tasks = Arc::new(Inline::default());
        let parts = Parts {
            home: id,
            tasks: tasks.clone(),
            catalog: opus::ops::declare(sanctum::ops::declare(Catalog::default())),
            entries: Arc::new(compendium::ports::Facts),
            fences: Arc::new(RunFences::default()),
            ..Parts::default()
        };
        let parts = parts.with_domains(&[compendium::DOMAIN, opus::DOMAIN]);
        let gate = lines(vec![LineAnswer::Allow; 4]);
        let sanctum = Arc::new(gate.sanctum(parts));
        // Its builds run there too.
        let builds = locus.builds().client(id);
        let quota = Arc::new(NoQuota);
        let compendium = Compendium::new(
            sanctum.clone(),
            builds,
            Arc::new(Outside::default()),
            quota,
            Vec::new(),
        );
        let compendium = Arc::new(compendium);
        let me = people().seated[0];
        let shipped = Shipped::all(&seed()).unwrap();
        let filled = compendium::testkit::fill(&compendium, athanor_of(me), &shipped);
        filled.await.unwrap();
        let opus = locus.opus(sanctum.clone(), compendium);
        Self {
            sanctum,
            opus,
            tasks,
            me,
        }
    }

    async fn starts(&self, arguments: serde_json::Value) -> RunId {
        let args = json!({ "entry": HTTP, "function": "api#fetch", "input": arguments });
        let (first, who) = (self.opus.clone(), person(self.me));
        let started = self.sanctum.gate().answer::<RunStart>(
            &who,
            call(&args),
            |call| Box::pin(async move { RunHandlers::start(&*first, call).await }),
            unrepeatable,
        );
        let started = started.await.unwrap();
        let RunStartAnswer::Started { run } = serde_json::from_str(started.answer.get()).unwrap();
        run
    }

    async fn stands(&self, run: RunId) -> RunState {
        let (opus, athanor) = (self.opus.clone(), athanor_of(self.me));
        let read = self.sanctum.store().read(move |tx| {
            let grant = arca::testkit::athanor(tx, athanor);
            opus.runs().get(&tx.athanor(&grant), run)
        });
        read.await.unwrap().unwrap().state
    }

    async fn stops(&self, run: RunId) {
        let (opus, athanor) = (self.opus.clone(), athanor_of(self.me));
        let stopped = self.sanctum.store().write(Lane::Normal, move |tx| {
            let grant = arca::testkit::athanor(tx, athanor);
            opus.runs().end(&tx.athanor(&grant), run)
        });
        stopped.await.unwrap();
    }

    /// How `run` ended, once it has.
    async fn ends(&self, run: RunId) -> RunEnd {
        let mut ended = self.sanctum.store().signal(opus::RUN_ENDED);
        let ends = async {
            loop {
                if let RunState::Ended(end) = self.stands(run).await {
                    return end;
                }
                ended.changed().await.unwrap();
            }
        };
        let ends = tokio::time::timeout(Duration::from_secs(10), ends).await;
        ends.expect("it ends")
    }

    async fn does<O: Operation>(
        &self,
        args: serde_json::Value,
        first: impl FnOnce(
            Arc<Opus>,
            sanctum::Admitted<O>,
        )
            -> prima::task::BoxFuture<'static, Result<O::Answer, prima::Refusal>>,
    ) -> serde_json::Value {
        let (opus, who) = (self.opus.clone(), person(self.me));
        let done = self.sanctum.gate().answer::<O>(
            &who,
            call(&args),
            |call| first(opus, call),
            unrepeatable,
        );
        serde_json::from_str(done.await.unwrap().answer.get()).unwrap()
    }
}

/// Each way the vectors have a run end, and a runner that is gone.
#[tokio::test]
async fn a_run_does_what_was_said_of_its_reagent_and_ends_so() {
    let locus = FakeLocus::serve().await;
    let home = Home::on(&locus).await;
    let vectors = vectors("host_api");
    let mut ends = Vec::new();
    for case in vectors.cases("outcome_cases") {
        let Some(end) = case.get("end") else { continue };
        let (end, outcome) = (text(end).to_owned(), case["outcome"].clone());
        ends.push(end.clone());
        locus.plays(HTTP, move |guest| {
            let (end, outcome) = (end.clone(), outcome.clone());
            async move {
                let error = outcome["error"].as_str().unwrap_or_default();
                match end.as_str() {
                    "completed" => {
                        let output = value(&outcome["output"].to_string());
                        guest.returns(&output).await.ok();
                    }
                    "failed" => drop(guest.fails(error).await.ok()),
                    "refused" => {
                        let reason = BoundaryRefusal::from_name(text(&outcome["reason"])).unwrap();
                        drop(guest.is_refused(reason).await.ok());
                    }
                    "abandoned" => drop(guest.is_abandoned(error).await.ok()),
                    other => panic!("nobody plays {other}"),
                }
            }
        });
        let run = home.starts(json!({ "url": "https://wttr.in/" })).await;
        let ended = home.ends(run).await;
        match ends.last().unwrap().as_str() {
            "completed" => {
                let output = value(&case["outcome"]["output"].to_string());
                assert_eq!(ended, RunEnd::Completed(output));
            }
            "refused" => {
                let reason = text(&case["outcome"]["reason"]);
                let RunEnd::Failed(why) = ended else {
                    panic!("a refused call ends failed: {ended:?}");
                };
                assert_eq!(why.reason.as_str(), reason);
                let read = home
                    .does::<RunGet>(json!({ "run": run }), |opus, call| {
                        Box::pin(async move { RunHandlers::get(&*opus, call).await })
                    })
                    .await;
                let view = &read["run"]["run"];
                assert_eq!(view["state"], "failed", "{read}");
                assert_eq!(view["call_refusal"], reason, "{read}");
                assert!(view.get("reason").is_none(), "{read}");
            }
            "abandoned" => assert_eq!(ended, RunEnd::Uncertain),
            other => {
                let RunEnd::Failed(why) = ended else {
                    panic!("{other}: {ended:?}")
                };
                let error = text(&case["outcome"]["error"]);
                let said = format!("It did not finish. The reagent's own words: \"{error}\"");
                assert_eq!(why.message, said, "{other}");
            }
        }
    }
    assert_eq!(ends, ["completed", "failed", "refused", "abandoned"]);

    locus.plays(HTTP, |guest| guest.exits());
    let run = home.starts(json!({})).await;
    let RunEnd::Failed(why) = home.ends(run).await else {
        panic!("its runner is gone")
    };
    assert_eq!(why.reason.as_str(), "runner_exited");
    assert_eq!(locus.given().len(), 5);
}

/// What a run calls its home for is answered as it is to a shipped runner,
/// and one that its person stops is ended where it runs.
#[tokio::test]
async fn a_run_calls_its_home_and_goes_no_further_than_its_home_lets_it() {
    let locus = FakeLocus::serve().await;
    let home = Home::on(&locus).await;
    locus.plays(HTTP, |mut guest| async move {
        let called = guest.called_with();
        let rate = guest.calls(Callback::TakeRate, r#"{"bucket":"http"}"#);
        assert_eq!(rate.await.ok(), Value::Bool(true));
        guest.returns(&called).await.ok();
    });
    let run = home.starts(json!({ "url": "https://wttr.in/" })).await;
    let RunEnd::Completed(called) = home.ends(run).await else {
        panic!("it returned")
    };
    assert!(json::write(&called).contains("https://wttr.in/"));

    let (runs, mut running) = mpsc::unbounded_channel();
    locus.plays(HTTP, move |guest| {
        let runs = runs.clone();
        async move {
            // It holds what it says until it is gone itself.
            let (said, still) = tokio::sync::oneshot::channel::<()>();
            runs.send(still).unwrap();
            std::future::pending::<()>().await;
            drop((guest, said));
        }
    });
    home.opus.start();
    let (_stop, upkeep) = home.tasks.take("opus.upkeep").unwrap();
    tokio::spawn(upkeep);
    let run = home.starts(json!({})).await;
    let still = running.recv().await.unwrap();
    home.stops(run).await;
    let gone = tokio::time::timeout(Duration::from_secs(10), still).await;
    assert!(gone.expect("it is ended").is_err());
    let told = locus.told_to_end();
    assert!(
        told.iter().any(|it| it.ends_with(&run.to_string())),
        "{told:?}"
    );
}

/// Its home's programs run where its runs do.
#[tokio::test]
async fn a_program_of_its_home_runs_at_the_same_locus() {
    let locus = FakeLocus::serve().await;
    let home = Home::on(&locus).await;
    locus.backends().plays("the-shell", || {
        |heard: Heard<'_>| match heard {
            Heard::Bytes(bytes) => vec![Does::Writes(bytes.to_vec())],
            _ => Vec::new(),
        }
    });
    let shell = json!({
        "program": "shell", "way": "terminal", "command": "the-shell",
        "folder": { "kept": { "megabytes": 64 } },
    });
    home.does::<ProgramCreate>(shell, |opus, call| {
        Box::pin(async move { ProgramHandlers::create(&*opus, call).await })
    })
    .await;
    let open = json!({ "program": "shell", "act": { "open": { "columns": 80, "rows": 24 } } });
    home.does::<ProgramSession>(open, |opus, call| {
        Box::pin(async move { ProgramHandlers::session(&*opus, call).await })
    })
    .await;
    let running = locus.backends().until_running(1).await;
    assert_eq!(running.len(), 1);
}
