// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A whole Locus in the test's own process: its runs, its builds and its
//! programs, each over the wire the shipped role speaks. A test says what a
//! run of a reagent does, and how it ends.
//!
//! ```
//! # #[tokio::main(flavor = "current_thread")]
//! # async fn main() {
//! use opus::testkit::FakeLocus;
//! use opus::testkit::locus::backends::{Does, Heard};
//! use prima::json::Value;
//!
//! let locus = FakeLocus::serve().await;
//! locus.plays("r:local.greeter", |guest| async move {
//!     guest.returns(&Value::from("hello")).await;
//! });
//! locus.backends().plays("a-shell", || {
//!     |heard: Heard<'_>| match heard {
//!         Heard::Line(line) => vec![Does::line(line)],
//!         _ => Vec::new(),
//!     }
//! });
//! # }
//! ```

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, MutexGuard, OnceLock, PoisonError, Weak};

use compendium::Compendium;
use prima::EntryRef;
use prima::json::{self, Members, Value, object};
use prima::locus::host_api::Callback;
use prima::task::BoxFuture;
use sanctum::Sanctum;
use tokio::task::AbortHandle;

use super::backends::FakeBackends;
use super::builds::BuildsRole;
use super::worker::{Reply, Runner, SERVICE, Started, Worker, report, root};
use crate::testkit::Hosts;
use crate::{EgressPolicy, LocusEndpoint, Opus};

/// What a run of a reagent does.
type Play = Arc<dyn Fn(Guest) -> BoxFuture<'static, ()> + Send + Sync>;

/// A run that was given out, as its Locus knows it.
struct Given {
    /// As the wire writes it.
    execution_id: String,
    plays: Option<AbortHandle>,
}

struct Whole {
    worker: String,
    backends: FakeBackends,
    builds: BuildsRole,
    hosts: Hosts,
    /// By the reagent's name without its version.
    plays: Mutex<BTreeMap<String, Play>>,
    given: Mutex<Vec<Given>>,
    ended: Mutex<Vec<String>>,
    /// The home its runs call back. Whoever is on this Locus keeps it.
    opus: OnceLock<Weak<Opus>>,
    serves: OnceLock<AbortHandle>,
}

impl Drop for Whole {
    fn drop(&mut self) {
        if let Some(serves) = self.serves.get() {
            serves.abort();
        }
    }
}

fn lock<T>(held: &Mutex<T>) -> MutexGuard<'_, T> {
    held.lock().unwrap_or_else(PoisonError::into_inner)
}

/// A Locus that runs what a test says. Clones are the same one, and it ends
/// with the last of them.
#[derive(Clone)]
pub struct FakeLocus(Arc<Whole>);

impl FakeLocus {
    /// One whose runs find no host.
    pub async fn serve() -> Self {
        Self::finding(Hosts::default()).await
    }

    /// One whose home finds these hosts and no other.
    #[expect(
        clippy::disallowed_methods,
        reason = "a test starts work of its own, under no home's scope"
    )]
    pub async fn finding(hosts: Hosts) -> Self {
        let mut worker = Worker::serve().await;
        let whole = Arc::new(Whole {
            worker: worker.url.clone(),
            backends: FakeBackends::serve().await,
            builds: BuildsRole::start().await,
            hosts,
            plays: Mutex::default(),
            given: Mutex::default(),
            ended: Mutex::default(),
            opus: OnceLock::new(),
            serves: OnceLock::new(),
        });
        let serving = Arc::downgrade(&whole);
        let serves = tokio::spawn(async move {
            loop {
                tokio::select! {
                    Some(started) = worker.started.recv() => {
                        let Some(whole) = serving.upgrade() else { return };
                        whole.runs(started);
                    }
                    Some(run) = worker.killed.recv() => {
                        let Some(whole) = serving.upgrade() else { return };
                        whole.ends(run);
                    }
                    else => return,
                }
            }
        });
        // Nobody else has it yet.
        let _ = whole.serves.set(serves.abort_handle());
        Self(whole)
    }

    /// An Opus on this Locus, which its runs call back. A Locus is one
    /// home's.
    pub fn opus(&self, sanctum: Arc<Sanctum>, compendium: Arc<Compendium>) -> Arc<Opus> {
        let hosts = self.0.hosts.clone();
        let opus = Arc::new(hosts.opus(sanctum, compendium, self.endpoint()));
        let is_first = self.0.opus.set(Arc::downgrade(&opus)).is_ok();
        assert!(is_first, "a Locus is one home's");
        opus
    }

    /// Where a home finds it. Its runs call back only an Opus it made
    /// (`FakeLocus::opus`).
    pub fn endpoint(&self) -> LocusEndpoint {
        LocusEndpoint {
            worker: self.0.worker.clone(),
            service: SERVICE.to_owned(),
            // They call back in this process, and never over the network.
            host_api: "http://127.0.0.1:1".to_owned(),
            root: root(),
            builds: Some(self.0.builds.endpoint()),
            egress: EgressPolicy::default(),
            backends: Some(self.0.backends.endpoint()),
        }
    }

    /// Each run of `reagent`, named without its version, does what `guest`
    /// does from now on. One that comes back without having ended goes on
    /// for as long as its home lets it, and so does one of a reagent nothing
    /// was said of.
    pub fn plays<F, P>(&self, reagent: &str, guest: F)
    where
        F: Fn(Guest) -> P + Send + Sync + 'static,
        P: Future<Output = ()> + Send + 'static,
    {
        let play: Play = Arc::new(move |of| Box::pin(guest(of)));
        lock(&self.0.plays).insert(reagent.to_owned(), play);
    }

    /// The service its home's programs run on. A brain or a browser of one
    /// is played with `testkit::programs`.
    pub fn backends(&self) -> &FakeBackends {
        &self.0.backends
    }

    /// The role its home's builds run on.
    pub fn builds(&self) -> &BuildsRole {
        &self.0.builds
    }

    /// Every run it was given so far, as the wire writes each.
    pub fn given(&self) -> Vec<String> {
        let given = lock(&self.0.given);
        given.iter().map(|it| it.execution_id.clone()).collect()
    }

    /// Every run its home told it to end so far.
    pub fn told_to_end(&self) -> Vec<String> {
        lock(&self.0.ended).clone()
    }
}

impl Whole {
    #[expect(
        clippy::disallowed_methods,
        reason = "a test starts work of its own, under no home's scope"
    )]
    fn runs(&self, started: Started) {
        let execution_id = started.assignment.attempt.execution_id.clone();
        let named = EntryRef::parse(&started.assignment.reagent.reference);
        let reagent = named.map(|it| it.unversioned().to_string());
        let play = reagent
            .ok()
            .and_then(|it| lock(&self.plays).get(&it).cloned());
        let opus = self.opus.get().and_then(Weak::upgrade);
        let plays = play.zip(opus).map(|(play, opus)| {
            let runs = async move {
                let mut runner = Runner::of(&opus, &started, "run_of_a_test");
                if matches!(runner.attach(&started).await, Reply::Ok(_)) {
                    play(Guest { runner, started }).await;
                }
            };
            tokio::spawn(runs).abort_handle()
        });
        lock(&self.given).push(Given {
            execution_id,
            plays,
        });
    }

    fn ends(&self, run: String) {
        for given in lock(&self.given).iter() {
            if let Some(plays) = given.plays.as_ref().filter(|_| given.execution_id == run) {
                plays.abort();
            }
        }
        lock(&self.ended).push(run);
    }
}

/// A run, for whoever says what it does. Each call is signed and sealed as
/// the shipped runner does it, and answered by the home.
pub struct Guest {
    runner: Runner,
    started: Started,
}

impl Guest {
    /// The document its reagent is called with: its function and that one's
    /// arguments.
    pub fn called_with(&self) -> Value {
        json::read(self.started.input.as_bytes()).expect("a home writes JSON")
    }

    /// The runner itself, for a call that is to be spoiled.
    pub fn runner(&mut self) -> &mut Runner {
        &mut self.runner
    }

    /// Calls the home, with `args`, a JSON object.
    pub async fn calls(&mut self, callback: Callback, args: &str) -> Reply {
        self.runner.call(callback, args).await
    }

    /// Its function returned `output`.
    pub async fn returns(self, output: &Value) -> Reply {
        let end = [("status", "completed".into()), ("output", output.clone())];
        self.closes(Callback::Complete, end).await
    }

    /// It ended with this sentence.
    pub async fn fails(self, error: &str) -> Reply {
        let end = [
            ("status", "failed".into()),
            ("error", error.into()),
            ("abandoned", Value::Bool(false)),
        ];
        self.closes(Callback::Fail, end).await
    }

    /// The call itself was refused before anything of the reagent ran.
    pub async fn is_refused(self, error: &str) -> Reply {
        let end = [("status", "refused".into()), ("error", error.into())];
        self.closes(Callback::Fail, end).await
    }

    /// Its runner stopped it: what it did is not known.
    pub async fn is_abandoned(self, error: &str) -> Reply {
        let end = [
            ("status", "failed".into()),
            ("error", error.into()),
            ("abandoned", Value::Bool(true)),
        ];
        self.closes(Callback::Fail, end).await
    }

    /// Its runner is gone, and its worker service says so.
    pub async fn exits(self) {
        let runner = &self.runner;
        let gone = object([
            (
                "attempts",
                Value::List(vec![runner.attempt.attempt.as_str().into()]),
            ),
            ("member", runner.member.as_str().into()),
            ("runner", runner.runner.as_str().into()),
        ]);
        report(runner.home(), Callback::RunnerExited, &json::write(&gone)).await;
    }

    async fn closes<const N: usize>(
        mut self,
        callback: Callback,
        end: [(&'static str, Value); N],
    ) -> Reply {
        let attempt = &self.runner.attempt;
        let mut outcome = Members::new();
        for (name, value) in [
            ("attempt", Value::from(attempt.attempt.as_str())),
            ("execution_id", attempt.execution_id.as_str().into()),
            ("fence", attempt.fence.into()),
            ("uncertain", Value::List(Vec::new())),
        ]
        .into_iter()
        .chain(end)
        {
            outcome.insert(name.to_owned(), value);
        }
        let args = json::write(&object([("outcome", Value::Object(outcome))]));
        self.runner.call(callback, &args).await
    }
}
