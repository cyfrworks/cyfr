// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Runs: one started thing, and what became of it.

use std::collections::BTreeMap;

use arca::{AthanorTx, Head, Lane, RecordKind, ScopedRead, ScopedTx, WriteTx};
use prima::json::{self, Value, object};
use prima::locus::authority::{Authority, parse_duration};
use prima::locus::worker::{Assignment, Attempt, Dispatched, Reagent, Start, seal_attempt_keys};
use prima::{
    CardId, Class, EntryRef, Generation, Reason, Refusal, RunId, ScopeId, ScopeSet, Seq, b64,
};
use sanctum::{Admitted, Repeat};

use crate::Opus;
use crate::locus::{attempt_id, execution_id, now_ms, random};
use crate::ops::RunStart;
use crate::rows::{Claim, Run};

/// Rises when a run is started.
pub const RUN_STARTED: Head = Head::new("opus.run.started");
/// Rises when a run says something more.
pub const RUN_EVENTS: Head = Head::new("opus.run.events");
/// Rises when a run ends.
pub const RUN_ENDED: Head = Head::of(RecordKind::new("opus.run.ended"));

/// How long a worker service has to claim an attempt it was given.
const CLAIM_MS: u64 = 30_000;
/// How long an attempt is its runner's between two renewals.
pub(crate) const LEASE_MS: u64 = 180_000;

const NOT_FOUND: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("run_not_found"),
    "There is no such run here.",
);
const NOT_ARGUMENTS: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("input_not_object"),
    "A function is called with its arguments by name.",
);
const UNASSIGNABLE: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("run_unassignable"),
    "This could not be started.",
);
pub(crate) const RUNNER_EXITED: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("runner_exited"),
    "What ran this stopped before it was done.",
);
const UNDELIVERABLE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("reagent_too_large"),
    "This reagent is too large to be run.",
);
const REFUSED_BY_LOCUS: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("locus_refused"),
    "Nothing can run just now.",
);

/// What runs a run: Locus, or a test's script.
pub(crate) enum Engine {
    Locus,
    #[cfg(feature = "testkit")]
    Scripted(crate::testkit::Scripted),
}

/// Where a run is.
#[derive(Debug, Clone, PartialEq)]
pub enum RunState {
    Running,
    /// It waits for its person at this card.
    Parked(CardId),
    Ended(RunEnd),
}

/// How a run ended.
#[derive(Debug, Clone, PartialEq)]
pub enum RunEnd {
    /// Its function returned this.
    Completed(Value),
    Failed(Refusal),
    /// Its person, or the turn it was for, ended it.
    Stopped,
    /// It stopped at a question nobody was watching.
    Lapsed,
    /// It may have done what it was asked. Nobody asks again.
    Uncertain,
}

/// A run as its person sees it.
#[derive(Debug, Clone, PartialEq)]
pub struct RunView {
    pub id: RunId,
    /// At the version it ran.
    pub entry: EntryRef,
    pub function: String,
    pub state: RunState,
    /// Everything it drew on.
    pub read_scopes: ScopeSet,
    /// The posts it made whose effect nobody knows. They stay with the run
    /// however it ended: an outcome says what the function returned, and
    /// not that everything it asked for is known to have happened or not.
    pub uncertain_posts: Vec<UncertainPost>,
}

/// One post of a run whose effect is not known: the request may have gone
/// out, and nobody asks again.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UncertainPost {
    /// What was posted: `fetch` for a request, or the host call's name.
    pub op: String,
    /// The post's own id: a request's call id or its pin's, a call's nonce.
    pub key: String,
}

/// One thing a run said while it ran.
#[derive(Debug, Clone, PartialEq)]
pub struct RunEvent {
    pub seq: Seq,
    pub event: Value,
}

pub struct Runs<'o> {
    pub(crate) opus: &'o Opus,
}

impl Runs<'_> {
    /// Starts a run. It is on its way once this answers, and its row holds
    /// the key it was asked for under.
    pub async fn start(&self, op: Admitted<RunStart>) -> Result<RunId, Refusal> {
        match &self.opus.engine {
            Engine::Locus => self.opus.admit(op).await,
            #[cfg(feature = "testkit")]
            Engine::Scripted(script) => script.start(self.opus.sanctum.store(), op).await,
        }
    }

    /// The run this very call started when it was first made, by the key its
    /// row holds. Nothing is started.
    pub async fn started(&self, op: Repeat<RunStart>) -> Result<RunId, Refusal> {
        match &self.opus.engine {
            Engine::Locus => {
                let rows = self.opus.rows.clone();
                let found = self.opus.sanctum.store().read(move |tx| {
                    let scope = op.read(tx)?.scope();
                    rows.by_key(scope, op.key())
                        .ok_or(Repeat::<RunStart>::unanswerable())
                });
                found.await
            }
            #[cfg(feature = "testkit")]
            Engine::Scripted(script) => script.started_by(self.opus.sanctum.store(), op).await,
        }
    }

    /// The run, or none of this scope's.
    pub fn get(&self, rows: &impl ScopedRead, id: RunId) -> Result<Option<RunView>, Refusal> {
        match &self.opus.engine {
            Engine::Locus => Ok(self.opus.rows.of(rows.scope(), id, |run| run.view())),
            #[cfg(feature = "testkit")]
            Engine::Scripted(script) => Ok(script.of(rows.scope(), id)),
        }
    }

    /// What it said after `after`, in order.
    pub fn events(
        &self,
        rows: &impl ScopedRead,
        id: RunId,
        after: Seq,
    ) -> Result<Vec<RunEvent>, Refusal> {
        let said = |run: &mut Run| {
            let later = run.events.iter().filter(|event| event.seq > after);
            later.cloned().collect()
        };
        match &self.opus.engine {
            Engine::Locus => self.opus.rows.of(rows.scope(), id, said).ok_or(NOT_FOUND),
            // A scripted run says nothing.
            #[cfg(feature = "testkit")]
            Engine::Scripted(script) => {
                let known = script.of(rows.scope(), id);
                known.map(|_| Vec::new()).ok_or(NOT_FOUND)
            }
        }
    }

    /// Ends a run in the transaction of whatever it was for. A run that has
    /// ended stays as it did.
    pub fn end(&self, tx: &AthanorTx<'_, '_>, id: RunId) -> Result<(), Refusal> {
        match &self.opus.engine {
            Engine::Locus => {
                let stopped = self.opus.rows.of(tx.scope(), id, |run| {
                    let live = !run.ended();
                    run.end(RunEnd::Stopped);
                    // Its worker service is told once this has committed:
                    // nothing leaves the home for a stop that did not.
                    run.kill_owed |= live;
                    live
                });
                if stopped == Some(true) {
                    tx.signal(RUN_ENDED);
                }
                Ok(())
            }
            #[cfg(feature = "testkit")]
            Engine::Scripted(script) => {
                if script.of(tx.scope(), id).is_some() {
                    script.ends(id, RunEnd::Stopped);
                }
                Ok(())
            }
        }
    }
}

impl Runs<'_> {
    /// Tells every run of this opening that waits at `card` what its person answered, in
    /// the transaction that heard of it. The call that waited is made
    /// again, and decided then.
    pub fn card_settled(&self, tx: &WriteTx<'_>, card: CardId, allowed: bool) {
        self.opus.rows.settle(card, allowed);
        tx.home::<crate::tables::OpusTables>().signal(RUN_EVENTS);
    }
}

/// The document a runner calls a reagent's function with.
fn call_document(function: &str, arguments: &Value) -> String {
    json::write(&object([
        ("function", function.into()),
        ("args", arguments.clone()),
    ]))
}

/// What an admitted run is started with.
struct Admission {
    scope: ScopeId,
    input: String,
}

impl Opus {
    /// Admits a run in one transaction, and starts it once that commits.
    async fn admit(&self, op: Admitted<RunStart>) -> Result<RunId, Refusal> {
        self.locus.endpoint()?;
        let id = RunId::mint(now_ms(), random()?);
        let (compendium, rows) = (self.compendium.clone(), self.rows.clone());
        let admitted = self.sanctum.store().write(Lane::Normal, move |tx| {
            let grant = op.enter(tx)?;
            let athanor = tx.athanor(&grant);
            let args = op.args();
            if args.input.value().as_object().is_none() {
                return Err(NOT_ARGUMENTS);
            }
            let entries = compendium.entries();
            let runnable = entries.runnable(&athanor, &args.entry)?;
            let reagent = entries.artifact(&athanor, runnable.artifact.digest)?;
            if !crate::host::deliverable(reagent.len()) {
                return Err(UNDELIVERABLE);
            }
            let scope = athanor.scope();
            rows.insert(Run {
                id,
                scope,
                person: op.person(),
                runnable,
                reagent,
                function: args.function.clone(),
                state: RunState::Running,
                key: op.key().cloned(),
                fence: Generation::FIRST,
                claim: Claim::Assigned,
                lines: BTreeMap::new(),
                pins: BTreeMap::new(),
                events: Vec::new(),
                rates: BTreeMap::new(),
                holds_credential: false,
                closed: None,
                claim_until: tx.now().0 + CLAIM_MS,
                lease_until: 0,
                uncertain: Vec::new(),
                kill_owed: false,
            });
            athanor.signal(RUN_STARTED);
            Ok(Admission {
                scope,
                input: call_document(&args.function, args.input.value()),
            })
        });
        let Admission { scope, input } = admitted.await?;
        if let Err(why) = self.dispatch(scope, id, input).await {
            // Whoever waits for it is told it ended, as of any other end.
            let rows = self.rows.clone();
            let ended = self.sanctum.store().write(Lane::Normal, move |tx| {
                rows.of(scope, id, |run| run.end(why));
                tx.home::<crate::tables::OpusTables>().signal(RUN_ENDED);
                Ok::<_, Refusal>(())
            });
            ended.await?;
        }
        Ok(id)
    }

    /// Gives the run's attempt to the worker service. What it is refused
    /// for is how the run ends.
    async fn dispatch(&self, scope: ScopeId, id: RunId, input: String) -> Result<(), RunEnd> {
        let failed = |why: Refusal| RunEnd::Failed(why);
        let endpoint = self.locus.endpoint().map_err(failed)?;
        let boot = self.locus.boot().await.map_err(failed)?;
        let store = self.sanctum.store();
        let home = store.home();
        let read = |run: &mut Run| (run.person, run.runnable.clone(), run.fence.get());
        let (person, runnable, fence) = self.rows.of(scope, id, read).ok_or(failed(NOT_FOUND))?;
        let attempt = Attempt {
            athanor_id: format!("{home}/{scope}"),
            execution_id: execution_id(home, id),
            attempt: attempt_id(home, id, fence),
            fence,
            generation: store.generation().get(),
            service: endpoint.service.clone(),
        };
        let unassignable = || failed(UNASSIGNABLE);
        let node = runnable.entry.unversioned().to_string();
        let authority = Authority {
            node: Some(node),
            limits: runnable.limits.clone(),
            egress: runnable.egress.clone(),
        };
        let budget = format!("bgt_{}", b64::encode_url(&random::<12>().map_err(failed)?));
        let authority = authority.write_root(&runnable.manifest.to_string(), &budget);
        let timeout_ms = parse_duration(&runnable.limits.timeout);
        let timeout_ms = timeout_ms.and_then(|ms| u64::try_from(ms).ok());
        let now = now_ms();
        let assignment = Assignment {
            attempt: attempt.clone(),
            boot: boot.clone(),
            member: store.activation().to_string(),
            host_url: Some(endpoint.host_api.clone()),
            issued_at: now,
            claim_by: now + CLAIM_MS,
            parent_execution_id: None,
            root_execution_id: attempt.execution_id.clone(),
            step: None,
            actor: object([
                ("authenticated", Value::Bool(true)),
                ("user_id", person.to_string().as_str().into()),
            ]),
            authority: authority.map_err(|_| unassignable())?,
            reagent: Reagent {
                reference: runnable.entry.to_string(),
                digest: runnable.artifact.digest,
                declared_needs: runnable
                    .needs
                    .iter()
                    .map(|need| need.name.clone())
                    .collect(),
                activation_digest: None,
                libraries: 0,
            },
            input_digest: prima::digest::Digest::of(input.as_bytes()),
            timeout_ms: timeout_ms.ok_or_else(unassignable)?,
            deadline: now + timeout_ms.ok_or_else(unassignable)?,
            lease_until: now + LEASE_MS,
        };
        let root = &endpoint.root;
        let token = assignment.sign(&root.assign_key());
        let keys = root.attempt_keys(&attempt).map_err(|_| unassignable())?;
        let worker = root.worker_key(&endpoint.service);
        let seal = worker.map_err(|_| unassignable())?.dispatch_seal();
        let iv = random().map_err(failed)?;
        let sealed_keys = seal_attempt_keys(&seal, &attempt, &keys, &iv);
        let start = Start {
            assignment: token.map_err(|_| unassignable())?,
            input,
            sealed_keys: sealed_keys.map_err(|_| unassignable())?,
        };
        match self.locus.start(&boot, &start).await {
            Dispatched::Done => Ok(()),
            Dispatched::Refused(_) => Err(failed(REFUSED_BY_LOCUS)),
            // It may be running, and nobody asks twice.
            Dispatched::Lost => Err(RunEnd::Uncertain),
        }
    }

    /// Tells the worker service to end each run that was ended here, every
    /// time an end has committed and until `token` is cancelled.
    pub(crate) fn kills(&self) -> prima::task::Work {
        let (locus, rows) = (self.locus.clone(), self.rows.clone());
        let store = self.sanctum.store().clone();
        Box::new(move |token| {
            let (locus, rows, home) = (locus.clone(), rows.clone(), store.home());
            let mut ended = store.signal(RUN_ENDED);
            Box::pin(async move {
                loop {
                    for run in rows.owed_kills() {
                        drop(locus.kill(&execution_id(home, run)).await);
                    }
                    tokio::select! {
                        () = token.cancelled() => return prima::task::Exit::Done,
                        changed = ended.changed() => {
                            if changed.is_err() {
                                return prima::task::Exit::Done;
                            }
                        }
                    }
                }
            })
        })
    }
}
