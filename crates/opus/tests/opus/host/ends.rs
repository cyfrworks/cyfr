// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The end of a run whose person the home let in no more as it ended, and
//! lets in again: it is one end, owed once, whoever of all who may end it
//! comes to it first.

use std::path::Path;

use arca::testkit::read_by_hand;
use prima::RunId;
use sanctum::ops::{DoorAllow, DoorDeny, DoorHandlers};
use sanctum::testing::{bob, lets_in};
use sanctum::{Caller, RawCall};
use serde_json::value::to_raw_value;

use super::*;
use crate::ending::{Case, ended_everywhere, ends_there, runtime, said, says, started_for};
use crate::support::{Folder, signs_in};

/// The process, by its name among the tests.
const ENDS: &str = "host::ends::the_process_whose_person_comes_and_goes";

const RATE: &str = r#"{"bucket":"b"}"#;

fn raw(args: &serde_json::Value) -> RawCall {
    RawCall::new(to_raw_value(args).unwrap().into())
}

/// A home that someone administers and someone else has their runs in.
struct Two {
    home: Home,
    worker: Worker,
    admin: Caller,
    theirs: Caller,
}

impl Two {
    async fn new() -> Self {
        let worker = Worker::serve();
        let hosts = Hosts::default();
        let (home, admin) = Home::open_live(&worker.runtime, hosts, listed(&[])).await;
        lets_in(&home.sanctum, &bob()).await;
        let two = Self::of(worker, home, admin).await;
        let shipped = compendium::Shipped::all(&crate::support::seed()).unwrap();
        let filled = compendium::testkit::fill(&two.home.compendium, two.home.athanor, &shipped);
        filled.await.unwrap();
        two
    }

    /// The same in `folder`, which has them both.
    async fn within(folder: &Path) -> Self {
        let worker = Worker::serve();
        let custody = FakeCustody::default();
        let (home, admin) = Home::within(folder, &worker.runtime, Hosts::default(), custody).await;
        Self::of(worker, home, admin).await
    }

    /// Whoever was denied, and is let in again before anything else.
    async fn back(worker: Worker, home: Home, admin: Caller) -> Self {
        let theirs = admin.clone();
        let mut two = Self {
            home,
            worker,
            admin,
            theirs,
        };
        two.allows().await;
        two
    }

    async fn of(worker: Worker, mut home: Home, admin: Caller) -> Self {
        let (theirs, them, athanor) = signs_in(&home.sanctum, &bob()).await;
        (home.me, home.athanor) = (them, athanor);
        Self {
            home,
            worker,
            admin,
            theirs,
        }
    }

    /// A run of theirs, attached.
    async fn runs(&mut self) -> (RunId, Runner) {
        let run = self.asks().await.unwrap();
        let started = self.worker.started.recv().await.unwrap();
        let mut runner = Runner::of(&self.home.opus, &started, "run_one");
        assert_eq!(runner.attach(&started).await, Reply::Ok(value("{}")));
        (run, runner)
    }

    async fn asks(&self) -> Result<RunId, sanctum::GateRejection> {
        let started = self
            .home
            .start_as(&self.theirs, None, HTTP, "api#fetch", json!({}));
        started.await
    }

    async fn denies(&self) {
        let (args, door) = (
            json!({ "account": bob().identifier }),
            self.home.sanctum.clone(),
        );
        let denied = self.home.sanctum.gate().answer::<DoorDeny>(
            &self.admin,
            raw(&args),
            move |call| Box::pin(async move { DoorHandlers::deny(&*door, call).await }),
            sanctum::unrepeatable,
        );
        denied.await.map(drop).unwrap();
    }

    /// They are let in again, and sign in.
    async fn allows(&mut self) {
        let door = self.home.sanctum.clone();
        let account = bob().identifier;
        let seen = sanctum::testing::revision(&door, &account).await;
        let args = json!({ "account": account, "seen": seen });
        let allowed = self.home.sanctum.gate().answer::<DoorAllow>(
            &self.admin,
            raw(&args),
            move |call| Box::pin(async move { DoorHandlers::allow(&*door, call).await }),
            sanctum::unrepeatable,
        );
        allowed.await.map(drop).unwrap();
        self.theirs = signs_in(&self.home.sanctum, &bob()).await.0;
    }

    /// Has Opus hear of every right to act that changed so far.
    async fn hears(&self) {
        self.home.opus.start();
        let (_cancel, hears) = self.home.tasks.take("opus.standing").unwrap();
        // It does nothing but transactions, each to its end as it is polled.
        let idle = async {
            for _ in 0..64 {
                tokio::task::yield_now().await;
            }
        };
        tokio::select! {
            _ = hears => unreachable!("it hears for as long as the home is open"),
            () = idle => {}
        }
    }
}

/// Denied, a call of the run lands and ends it, and its person is let in
/// again before anybody heard that they were not.
#[tokio::test]
async fn a_run_that_ended_while_its_person_was_let_in_no_more_has_ended_once() {
    let mut two = Two::new().await;
    let (run, mut runner) = two.runs().await;
    two.denies().await;
    let late = runner.call(Callback::TakeRate, RATE).await;
    assert_eq!(late.refused().0, "lost");
    two.allows().await;
    let ended = two.home.run(run).await.unwrap().state;
    let RunState::Ended(RunEnd::Failed(why)) = &ended else {
        panic!("{ended:?}")
    };
    assert_eq!(why.reason.as_str(), "authority_ended");
    two.hears().await;
    // They start another, and it is over as it was.
    two.asks().await.unwrap();
    assert_eq!(two.home.run(run).await.unwrap().state, ended);
}

/// A run that was handed out, or that went on, as its person's account was
/// closed does nothing more, while it is closed and once they have it back,
/// though nobody heard of it meanwhile and no time of its own is over. What they
/// start then goes on.
#[tokio::test]
async fn a_run_from_before_its_person_s_account_was_closed_goes_on_no_more() {
    for (is_attached, is_back) in [(false, true), (true, true), (false, false), (true, false)] {
        let mut two = Two::new().await;
        let run = two.asks().await.unwrap();
        let started = two.worker.started.recv().await.unwrap();
        let mut runner = Runner::of(&two.home.opus, &started, "run_one");
        if is_attached {
            runner.attach(&started).await.ok();
        }
        let sanctum = two.home.sanctum.clone();
        let store = two.home.sanctum.store();
        let closed = store.write(arca::Lane::Control, move |tx| {
            sanctum::testing::closes_account(&sanctum, tx, &bob().identifier)
        });
        closed.await.unwrap();
        if is_back {
            two.theirs = signs_in(&two.home.sanctum, &bob()).await.0;
        }
        let late = if is_attached {
            runner.call(Callback::TakeRate, RATE).await
        } else {
            runner.attach(&started).await
        };
        two.theirs = signs_in(&two.home.sanctum, &bob()).await.0;
        assert_eq!(late.refused().0, "lost", "{is_attached} {is_back}");
        let ended = two.home.run(run).await.unwrap().state;
        let RunState::Ended(RunEnd::Failed(why)) = &ended else {
            panic!("{ended:?}")
        };
        assert_eq!(why.reason.as_str(), "authority_ended");
        let (_, mut runner) = two.runs().await;
        runner.call(Callback::TakeRate, RATE).await.ok();
    }
}

/// The other process: all of it in its order, from the run's own end on.
#[tokio::test]
async fn the_process_whose_person_comes_and_goes() {
    let Some(folder) = started_for() else {
        return;
    };
    let mut two = Two::within(&folder).await;
    let (run, mut runner) = two.runs().await;
    says(&folder, &run.to_string());
    ends_there();
    two.denies().await;
    let late = runner.call(Callback::TakeRate, RATE).await;
    assert_eq!(late.refused().0, "lost");
    two.allows().await;
    two.hears().await;
    two.asks().await.unwrap();
}

/// What the rows of the home in `folder` say of how `run` ended, its own and
/// the home's list, and how often that is owed.
fn ended(folder: &Path, run: &str) -> (Vec<String>, usize) {
    let of = |sql: &str| read_by_hand(folder, &sql.replace("RUN", run));
    let own = of("SELECT ended FROM opus_runs WHERE run_id = 'RUN' AND ended IS NOT NULL");
    let listed = of("SELECT ended FROM opus_live WHERE run_id = 'RUN' AND ended IS NOT NULL");
    let owed = of("SELECT 1 FROM outbox WHERE kind = 'opus.run.ended' AND source_id = 'RUN'");
    let said = own.into_iter().chain(listed);
    (said.map(|row| row[0].1.clone()).collect(), owed.len())
}

/// The home's process ends at any of its writes from the moment its person is denied
/// until they start another run. Whoever ends the run then, it has ended as
/// was first said, it is owed once, and nothing stands in the way of more.
#[test]
fn a_run_has_one_end_wherever_its_home_is_killed_meanwhile() {
    let made = Case(Folder::new());
    runtime().block_on(async {
        let custody = FakeCustody::default();
        let (home, admin) =
            Home::within(&made.0, &Runtime::nowhere(), Hosts::default(), custody).await;
        lets_in(&home.sanctum, &bob()).await;
        let two = Two::of(Worker::serve(), home, admin).await;
        let shipped = compendium::Shipped::all(&crate::support::seed()).unwrap();
        let filled = compendium::testkit::fill(&two.home.compendium, two.home.athanor, &shipped);
        filled.await.unwrap();
        two.home.closes().await;
    });
    ended_everywhere(&made.0, ENDS, "", |left| {
        let (case, how) = (&left.case, left.how());
        let run = said(&case.0);
        let (first, _) = ended(&case.0, &run);
        runtime().block_on(async {
            let worker = Worker::serve();
            let custody = FakeCustody::default();
            let hosts = Hosts::default();
            let (home, admin) = Home::within(&case.0, &worker.runtime, hosts, custody).await;
            home.opus.settle().await.unwrap();
            let two = Two::back(worker, home, admin).await;
            two.hears().await;
            let more = two.asks().await;
            assert!(more.is_ok(), "{how}: {}", more.unwrap_err());
            two.home.closes().await;
        });
        let (last, owed) = ended(&case.0, &run);
        assert_eq!(owed, 1, "{how}");
        assert!(
            !last.is_empty() && last.iter().all(|it| *it == last[0]),
            "{how}: {last:?}"
        );
        assert!(
            first.iter().all(|it| *it == last[0]),
            "{how}: {first:?}, then {last:?}"
        );
    });
}
