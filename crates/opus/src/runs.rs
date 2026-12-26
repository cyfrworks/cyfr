// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Runs: one started thing, and what became of it.

use std::sync::Arc;
use std::time::Duration;

use arca::{
    AthanorTx, Consumer, ConsumerSpec, Delivered, Head, Lane, Reaction, RecordKind, ScopedRead,
    ScopedTx, Store, WriteTx,
};
use compendium::Runnable;
use prima::json::{self, Value, object};
use prima::locus::authority::{Authority, parse_duration};
use prima::locus::worker::{Assignment, Attempt, Dispatched, Reagent, Start, seal_attempt_keys};
use prima::{
    CardId, Class, EntryRef, Generation, PersonId, Reason, Refusal, RunId, ScopeId, ScopeSet, Seq,
    b64,
};
use sanctum::{Admitted, CARD_SETTLED, CardSettled, Entered, Repeat};

use crate::locus::{Killed, LocusClient, attempt_id, execution_id, now_ms, random};
use crate::ops::RunStart;
use crate::tables::OpusTables;
use crate::{Opus, rows};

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
/// How often Opus looks for attempts nobody holds any more.
const TEND_EVERY: Duration = Duration::from_secs(1);

pub(crate) const EXPIRED: Refusal = Refusal::new(
    Class::Timeout,
    Reason::new("attempt_expired"),
    "What ran this stopped answering.",
);
const OPENING_GONE: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("opening_gone"),
    "The home restarted while this ran.",
);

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

impl RunEnd {
    /// What its function returned, or why whoever asked for it has nothing.
    pub fn returned(self) -> Result<Value, Refusal> {
        const STOPPED: Refusal = Refusal::new(
            Class::Cancelled,
            Reason::new("run_stopped"),
            "This was stopped before it was done.",
        );
        const LAPSED: Refusal = Refusal::new(
            Class::Cancelled,
            Reason::new("run_lapsed"),
            "Nobody was there to allow this.",
        );
        const NOT_KNOWN: Refusal = Refusal::new(
            Class::Uncertain,
            Reason::new("run_uncertain"),
            "It is not known what came of this.",
        );
        match self {
            Self::Completed(returned) => Ok(returned),
            Self::Failed(why) => Err(why),
            Self::Stopped => Err(STOPPED),
            Self::Lapsed => Err(LAPSED),
            Self::Uncertain => Err(NOT_KNOWN),
        }
    }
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
                let found = self.opus.sanctum.store().read(move |tx| {
                    let rows = op.read(tx)?;
                    let found = rows::by_key(&rows, &keyed(op.person(), op.key().key()))?;
                    found.ok_or(Repeat::<RunStart>::unanswerable())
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
            Engine::Locus => Ok(rows::view(rows, id)?),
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
        match &self.opus.engine {
            Engine::Locus => {
                rows::run(rows, id)?.ok_or(NOT_FOUND)?;
                Ok(rows::events(rows, id, after)?)
            }
            // A scripted run says nothing.
            #[cfg(feature = "testkit")]
            Engine::Scripted(script) => {
                let known = script.of(rows.scope(), id);
                known.map(|_| Vec::new()).ok_or(NOT_FOUND)
            }
        }
    }

    /// Ends a run in the transaction of whatever it was for. A run that has
    /// ended stays as it did. Its worker service is told once `tx` has
    /// committed: nothing leaves the home for a stop that did not.
    pub fn end(&self, tx: &AthanorTx<'_, '_>, id: RunId) -> Result<(), Refusal> {
        match &self.opus.engine {
            Engine::Locus => {
                let known = rows::run(tx, id)?.is_some();
                if known && rows::end(tx, id, &RunEnd::Stopped, true)? {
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

    /// Ends the run `person` asked for under `key`, if one was started, as
    /// `end` does: for whoever asked, and ends what it was for before it was
    /// answered which run that is. A start that has not committed by then is
    /// refused by whatever ended.
    pub fn end_by_key(
        &self,
        tx: &AthanorTx<'_, '_>,
        person: PersonId,
        key: &str,
    ) -> Result<(), Refusal> {
        let found = match &self.opus.engine {
            Engine::Locus => rows::by_key(tx, &keyed(person, key))?,
            #[cfg(feature = "testkit")]
            Engine::Scripted(script) => script.by_key(tx.scope(), person, key),
        };
        found.map_or(Ok(()), |run| self.end(tx, run))
    }

    /// Tells every run of the athanor of `tx` that waits at `card` what its
    /// person answered, in the transaction that heard of it. The call that
    /// waited is made again, and decided then.
    pub fn card_settled(
        &self,
        tx: &AthanorTx<'_, '_>,
        card: CardId,
        allowed: bool,
    ) -> Result<(), Refusal> {
        if matches!(self.opus.engine, Engine::Locus) && rows::settle(tx, card, allowed)? > 0 {
            tx.signal(RUN_EVENTS);
        }
        Ok(())
    }
}

/// Tells the runs that wait at a card what its person answered. What they
/// are told and this consumer's place are one commit.
pub(crate) struct Settled(pub(crate) Arc<Opus>);

impl Consumer for Settled {
    type Domain = OpusTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "opus.card",
        subscribes: &[CARD_SETTLED],
        cursors: "opus_cursors",
        parked: "opus_parked",
    };

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        let Self(opus) = self;
        let CardSettled { card, allowed } = record.read()?;
        if let Entered::Athanor(grant) = opus.sanctum.reactions().enter(tx, record)? {
            opus.runs()
                .card_settled(&tx.athanor(&grant), card, allowed)?;
        }
        Ok(Reaction::Done)
    }
}

/// The key a run was asked for under, as its row holds it.
fn keyed(person: PersonId, key: &str) -> String {
    format!("{person}/{key}")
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
    person: PersonId,
    runnable: Runnable,
    input: String,
}

impl Opus {
    /// Admits a run in one transaction, and starts it once that commits.
    async fn admit(&self, op: Admitted<RunStart>) -> Result<RunId, Refusal> {
        self.locus.endpoint()?;
        let id = RunId::mint(now_ms(), random()?);
        let compendium = self.compendium.clone();
        let opening = self.sanctum.store().activation().to_string();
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
            // The standing it was started by answers for it for as long as
            // it runs, beside its person.
            let (person, standing) = (op.person(), op.standing());
            let claim_until = tx.now().0 + CLAIM_MS;
            rows::assign(&athanor, id, &opening, (person, standing), claim_until)?;
            let key = op.key().map(|key| keyed(key.person(), key.key()));
            rows::admit(&athanor, id, &runnable.entry, &args.function, key)?;
            athanor.signal(RUN_STARTED);
            Ok(Admission {
                scope: athanor.scope(),
                person,
                input: call_document(&args.function, args.input.value()),
                runnable,
            })
        });
        let admission = admitted.await?;
        if let Err(why) = self.dispatch(id, admission).await {
            // Whoever waits for it is told it ended, as of any other end.
            let ended = self.sanctum.store().write(Lane::Normal, move |tx| {
                let home = tx.home::<OpusTables>();
                if rows::end(&home, id, &why, false)? {
                    home.signal(RUN_ENDED);
                }
                Ok::<_, Refusal>(())
            });
            ended.await?;
        }
        Ok(id)
    }

    /// Gives the run's attempt to the worker service. What it is refused
    /// for is how the run ends.
    async fn dispatch(&self, id: RunId, admission: Admission) -> Result<(), RunEnd> {
        let Admission {
            scope,
            person,
            runnable,
            input,
        } = admission;
        let failed = |why: Refusal| RunEnd::Failed(why);
        let endpoint = self.locus.endpoint().map_err(failed)?;
        let boot = self.locus.boot().await.map_err(failed)?;
        let store = self.sanctum.store();
        // Whatever it was for may have ended meanwhile, and it with that.
        let given_out = store.write(Lane::Normal, move |tx| {
            let attempt = rows::attempt(&tx.home::<OpusTables>(), id)?;
            Ok::<_, Refusal>(attempt.is_some_and(|attempt| !attempt.ended))
        });
        if !given_out.await.map_err(failed)? {
            return Ok(());
        }
        let home = store.home();
        let fence = Generation::FIRST.get();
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

    /// Ends every attempt an earlier opening gave out and left open. It only
    /// takes away, and a home whose disk is nearly full opens all the same.
    pub(crate) async fn orphans(&self) -> Result<(), Refusal> {
        let store = self.sanctum.store();
        let opening = store.activation().to_string();
        let ended = store.write(Lane::Control, move |tx| {
            let home = tx.home::<OpusTables>();
            if rows::orphan(&home, &opening, &OPENING_GONE)? > 0 {
                home.signal(RUN_ENDED);
            }
            Ok::<_, Refusal>(())
        });
        ended.await
    }

    /// Ends each attempt nobody holds any more, and tells the worker
    /// service to end each run that was ended here: every time an end has
    /// committed, and every so often, until `token` is cancelled.
    pub(crate) fn upkeep(&self) -> prima::task::Work {
        let locus = self.locus.clone();
        let store = self.sanctum.store().clone();
        Box::new(move |token| {
            let (locus, store) = (locus.clone(), store.clone());
            let mut ended = store.signal(RUN_ENDED);
            Box::pin(async move {
                let mut unreached = None;
                loop {
                    tend(&store, &locus, &mut unreached).await;
                    tokio::select! {
                        () = token.cancelled() => return prima::task::Exit::Done,
                        () = tokio::time::sleep(TEND_EVERY) => {}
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

/// One round of upkeep. An attempt past its time is ended in a transaction
/// of the writer, and a worker service is told of an end only after the
/// transaction that made it has committed: what is read as owed here is
/// committed. An end stays owed until the service says it runs the run no
/// more, and is asked for again at the next round. All of it only takes
/// away, and is done though the disk is nearly full.
///
/// `unreached` is the run whose kill the service last said nothing to. A
/// round ends there, so that a service that is gone costs one wait a round,
/// and the next round begins after it, so that a run whose kill is never
/// answered keeps no other waiting.
async fn tend(store: &Store, locus: &LocusClient, unreached: &mut Option<RunId>) {
    let owed = store.write(Lane::Control, |tx| {
        let home = tx.home::<OpusTables>();
        if rows::lapse(&home, tx.now().0, &EXPIRED)? > 0 {
            home.signal(RUN_ENDED);
        }
        Ok::<_, Refusal>(rows::owed(&home)?)
    });
    // A process that no longer holds the home tells nobody anything.
    let Ok(mut owed) = owed.await else {
        return;
    };
    if owed.is_empty() {
        return;
    }
    // They are in the order of their ids.
    let after = unreached.take();
    let first = after.map_or(0, |after| owed.partition_point(|run| *run <= after));
    let first = first % owed.len();
    owed.rotate_left(first);
    let home = store.home();
    let mut told = Vec::new();
    for run in owed {
        match locus.kill(&execution_id(home, run)).await {
            Killed::Ended => told.push(run),
            // It is owed still, and asked for again at the next round. The
            // next is asked for all the same: one the service never ends
            // keeps no other waiting.
            Killed::Owed => {}
            // A service that says nothing may not be there for the next
            // either: the next is the first to be asked for next time.
            Killed::Unreached => {
                *unreached = Some(run);
                break;
            }
        }
    }
    if told.is_empty() {
        return;
    }
    let told = store.write(Lane::Control, move |tx| {
        let home = tx.home::<OpusTables>();
        for run in told {
            rows::told(&home, run)?;
        }
        Ok::<_, Refusal>(())
    });
    drop(told.await);
}

#[cfg(test)]
mod tests {
    use std::path::Path;

    use compendium::testkit::FakeBuilds;
    use compendium::{Compendium, Shipped};
    use prima::locus::worker::Root;
    use prima::{Catalog, Secret, StandingId, TurnId};
    use sanctum::testing::{
        AllowGate, Fences, NoQuota, Parts, athanor_of, channel, people, person,
    };
    use sanctum::{Caller, Execution, RawCall, TurnClaim};

    use super::*;
    use crate::ops::RunStartArgs;
    use crate::testkit::Hosts;
    use crate::{EgressPolicy, LocusEndpoint};

    #[tokio::test]
    async fn a_run_is_answered_for_by_the_standing_that_began_whatever_asked_for_it() {
        let (me, fences) = (people().seated[0], Fences::default());
        let (chat, turn) = (StandingId::mint(1, [1; 10]), TurnId::mint(1, [1; 10]));
        let fence = Generation::FIRST;
        fences.open(me, Execution::Turn { turn, fence });
        let parts = Parts {
            catalog: crate::ops::declare(Catalog::default()),
            entries: Arc::new(compendium::ports::Facts),
            fences: Arc::new(fences),
            ..Parts::default()
        };
        let parts = parts.with_domains(&[compendium::DOMAIN, crate::DOMAIN]);
        let sanctum = Arc::new(AllowGate::default().sanctum(parts));
        let (builds, quota) = (Arc::new(FakeBuilds::default()), Arc::new(NoQuota));
        let compendium = Compendium::new(sanctum.clone(), builds, quota, Vec::new());
        let (compendium, store) = (Arc::new(compendium), sanctum.store().clone());
        let filling = compendium.clone();
        let filled = store.write(Lane::Normal, move |tx| {
            let seed = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../seed");
            let grant = arca::testkit::athanor(tx, athanor_of(me));
            let athanor = tx.athanor(&grant);
            filling.seed().fill(&athanor, &Shipped::all(&seed)?)
        });
        filled.await.unwrap();
        // Nothing listens there, so that each run ends as it is started. Its
        // row stays.
        let endpoint = LocusEndpoint {
            worker: "http://127.0.0.1:1".to_owned(),
            service: "wrk_test".to_owned(),
            host_api: "http://127.0.0.1:1".to_owned(),
            root: Root::new(Secret::new([7; 32])),
            egress: EgressPolicy::default(),
        };
        let opus = Hosts::default().opus(sanctum.clone(), compendium, endpoint);

        let step = |standing| Caller::Turn(TurnClaim::new(turn, fence, me, standing));
        for (caller, began) in [
            (person(me), None),
            (channel(chat, me), Some(chat)),
            (step(None), None),
            (step(Some(chat)), Some(chat)),
        ] {
            let args = RunStartArgs {
                entry: EntryRef::parse("r:local.http").unwrap(),
                function: "api#fetch".to_owned(),
                input: json::Document::parse("{}").unwrap(),
            };
            let call = RawCall::of(&args).unwrap();
            let call = sanctum.gate().admit::<RunStart>(&caller, call).await;
            let run = opus.runs().start(call.unwrap()).await.unwrap();
            let kept = store.write(Lane::Normal, move |tx| {
                rows::attempt(&tx.home::<OpusTables>(), run)
            });
            let kept = kept.await.unwrap().unwrap();
            assert_eq!((kept.person, kept.standing), (me, began));
        }
    }

    /// A worker service's own start, as the one of these tests says it.
    const BOOT: &str = "boot_test";

    /// What a test's worker service answers a kill.
    #[derive(Clone, Copy)]
    enum Kill {
        Done,
        /// No runner of its boot holds or held the run.
        NotHeld,
        /// The header did not verify.
        Refused,
        /// The word of a run it does not hold, at the status of a request
        /// it did not take for this home's.
        Disowned,
        /// Nothing that says.
        Lost,
        /// The connection is closed with no answer.
        Drops,
        /// The connection is held, and nothing is said on it.
        Stalls,
    }

    /// A worker service that says its start and answers each kill as the
    /// test last said, and keeps what it was asked: the callback, the start
    /// its header names, and the run.
    struct Service {
        url: String,
        asked: Arc<std::sync::Mutex<Vec<[String; 3]>>>,
        /// Whether it says its start, and what it answers a kill.
        answers: Arc<std::sync::Mutex<(bool, Kill)>>,
        /// The run whose kill it answers otherwise, and how.
        stuck: Arc<std::sync::Mutex<Option<(String, Kill)>>>,
    }

    impl Service {
        #[expect(
            clippy::disallowed_methods,
            reason = "a test's worker service answers under no home's scope"
        )]
        async fn serve() -> Self {
            use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let url = format!("http://{}", listener.local_addr().unwrap());
            let asked = Arc::new(std::sync::Mutex::new(Vec::new()));
            let answers = Arc::new(std::sync::Mutex::new((true, Kill::Done)));
            let stuck = Arc::new(std::sync::Mutex::new(None::<(String, Kill)>));
            let (keeps, says, sticks) = (asked.clone(), answers.clone(), stuck.clone());
            tokio::spawn(async move {
                while let Ok((stream, _)) = listener.accept().await {
                    let mut stream = BufReader::new(stream);
                    let (mut length, mut boot) = (0, String::new());
                    loop {
                        let mut line = String::new();
                        stream.read_line(&mut line).await.unwrap();
                        let Some((name, value)) = line.trim_end().split_once(": ") else {
                            if line.trim_end().is_empty() {
                                break;
                            }
                            continue;
                        };
                        if name == "content-length" {
                            length = value.parse().unwrap();
                        }
                        if name == prima::locus::envelope::AUTH_HEADER {
                            let named = value.split(' ').find_map(|it| it.strip_prefix("boot="));
                            boot = named.unwrap().to_owned();
                        }
                    }
                    let mut body = vec![0; length];
                    stream.read_exact(&mut body).await.unwrap();
                    let (op, args) = prima::locus::envelope::read_request(&body).unwrap();
                    let run = args.get("execution_id").and_then(Value::as_text);
                    let run = run.unwrap_or_default().to_owned();
                    keeps.lock().unwrap().push([op.clone(), boot, run.clone()]);
                    let (starts, mut kill) = *says.lock().unwrap();
                    if let Some((_, other)) =
                        sticks.lock().unwrap().as_ref().filter(|it| it.0 == run)
                    {
                        kill = *other;
                    }
                    match (op.as_str(), kill) {
                        ("kill", Kill::Drops) => continue,
                        ("kill", Kill::Stalls) => {
                            tokio::spawn(async move {
                                tokio::time::sleep(Duration::from_secs(60)).await;
                                drop(stream);
                            });
                            continue;
                        }
                        _ => {}
                    }
                    let answer = Self::answer(&op, starts, kill);
                    let answer = format!(
                        "HTTP/1.1 {} X\r\ncontent-length: {}\r\n\r\n{}",
                        answer.0,
                        answer.1.len(),
                        answer.1
                    );
                    let _ = stream.write_all(answer.as_bytes()).await;
                }
            });
            Self {
                url,
                asked,
                answers,
                stuck,
            }
        }

        fn answer(op: &str, starts: bool, kill: Kill) -> (u16, String) {
            use prima::locus::envelope::{write_error, write_ok};
            let refused = |status, why| (status, write_error(why, &json::Members::default()));
            match (op, kill) {
                ("status", _) if starts => {
                    let status = format!(
                        r#"{{"attempts":[],"boot":"{BOOT}","memory_bytes":null,"refusal":null,
                        "runners":{{"busy":0,"fresh":1,"idle":0,"tainted":0}},"service":"wrk_test"}}"#
                    );
                    (200, write_ok(&json::read(status.as_bytes()).unwrap()))
                }
                ("status", _) => refused(500, "lost"),
                (_, Kill::Done) => (200, write_ok(&Value::Bool(true))),
                (_, Kill::NotHeld) => refused(200, "not_found"),
                (_, Kill::Refused) => refused(401, "bad_mac"),
                (_, Kill::Disowned) => refused(401, "not_found"),
                (_, Kill::Lost | Kill::Drops | Kill::Stalls) => refused(503, "unavailable"),
            }
        }

        /// What it was asked since the test last looked.
        fn asked(&self) -> Vec<[String; 3]> {
            std::mem::take(&mut *self.asked.lock().unwrap())
        }

        fn answers(&self, starts: bool, kill: Kill) {
            *self.answers.lock().unwrap() = (starts, kill);
        }

        /// Answers the kill of `run` as `kill`, whatever it answers the rest.
        fn sticks_at(&self, run: &str, kill: Kill) {
            *self.stuck.lock().unwrap() = Some((run.to_owned(), kill));
        }
    }

    /// A home on a clock the test holds, with an Opus on the Locus whose
    /// worker service is at `worker`. This opening has started nothing.
    fn opened(worker: &str) -> (Opus, arca::testkit::Clock) {
        let clock = arca::testkit::clock();
        let parts = Parts {
            clock: clock.clone(),
            catalog: crate::ops::declare(Catalog::default()),
            ..Parts::default()
        };
        let parts = parts.with_domains(&[compendium::DOMAIN, crate::DOMAIN]);
        let sanctum = Arc::new(AllowGate::default().sanctum(parts));
        let (builds, quota) = (Arc::new(FakeBuilds::default()), Arc::new(NoQuota));
        let compendium = Compendium::new(sanctum.clone(), builds, quota, Vec::new());
        let endpoint = LocusEndpoint {
            worker: worker.to_owned(),
            service: "wrk_test".to_owned(),
            host_api: "http://127.0.0.1:1".to_owned(),
            root: Root::new(Secret::new([7; 32])),
            egress: EgressPolicy::default(),
        };
        let opus = Hosts::default().opus(sanctum, Arc::new(compendium), endpoint);
        (opus, clock)
    }

    /// The attempt of a run that an earlier opening gave out and left open.
    async fn left_open(store: &Store, number: u8) -> RunId {
        let run = RunId::mint(u64::from(number), [number; 10]);
        let me = people().seated[0];
        let given = store.write(Lane::Normal, move |tx| {
            let until = tx.now().0 + CLAIM_MS;
            let home = tx.home::<OpusTables>();
            rows::assign(&home, run, "an earlier opening", (me, None), until)
        });
        given.await.unwrap();
        run
    }

    /// The runs whose end the worker service is still to be told of.
    async fn owed(store: &Store) -> Vec<RunId> {
        let owed = store.write(Lane::Control, |tx| rows::owed(&tx.home::<OpusTables>()));
        owed.await.unwrap()
    }

    /// What settles the last opening only takes away: a home that takes on
    /// nothing more opens, ends what was left open, and has its worker
    /// service end it.
    #[tokio::test]
    async fn a_home_whose_disk_is_nearly_full_settles_what_the_last_opening_left() {
        let service = Service::serve().await;
        let (opus, clock) = opened(&service.url);
        let store = opus.sanctum.store().clone();
        let run = left_open(&store, 1).await;
        clock.leave_free(0);
        arca::testkit::look_at_disk(&store);
        assert_eq!(store.reserve(), arca::ReserveState::Depleted);
        let taken = store.write(Lane::Normal, |_| Ok::<_, Refusal>(()));
        assert_eq!(taken.await.unwrap_err().class, Class::Unavailable);

        opus.settle().await.unwrap();
        let mut unreached = None;
        let kept = store.write(Lane::Control, move |tx| {
            rows::attempt(&tx.home::<OpusTables>(), run)
        });
        assert!(kept.await.unwrap().unwrap().ended);
        assert_eq!(owed(&store).await, [run]);

        tend(&store, &opus.locus, &mut unreached).await;
        let killed = execution_id(store.home(), run);
        assert_eq!(service.asked().last().unwrap()[2], killed);
        assert_eq!(owed(&store).await, []);
        assert_eq!(store.reserve(), arca::ReserveState::Depleted);
    }

    /// An opening that started nothing was told no start of its worker
    /// service. It asks, and the run an earlier opening left is ended there;
    /// until the service says it runs it no more, the end stays owed.
    #[tokio::test]
    async fn a_run_an_earlier_opening_left_is_owed_its_end_until_the_service_says_so() {
        let service = Service::serve().await;
        let (opus, _clock) = opened(&service.url);
        let store = opus.sanctum.store().clone();
        let both = [left_open(&store, 1).await, left_open(&store, 2).await];
        opus.settle().await.unwrap();
        assert_eq!(owed(&store).await, both);
        assert!(service.asked().is_empty());
        let mut unreached = None;

        let of = |run: RunId| execution_id(store.home(), run);
        let line = |op: &str, boot: &str, run: &str| [op, boot, run].map(str::to_owned);
        let learns = line("status", "boot_unknown", "");
        // The service is there and ends nothing: each is asked for under
        // the start it says, and both are still owed. Neither is its word
        // for a run it does not hold an end at another status than its own.
        for unsettled in [Kill::Lost, Kill::Refused, Kill::Disowned] {
            service.answers(true, unsettled);
            tend(&store, &opus.locus, &mut unreached).await;
            let asked = [
                learns.clone(),
                line("kill", BOOT, &of(both[0])),
                learns.clone(),
                line("kill", BOOT, &of(both[1])),
            ];
            assert_eq!(service.asked(), asked);
            assert_eq!(owed(&store).await, both);
        }
        // It does not say its start: no kill is addressed to it.
        service.answers(false, Kill::Done);
        tend(&store, &opus.locus, &mut unreached).await;
        assert_eq!(service.asked(), std::slice::from_ref(&learns));
        assert_eq!(owed(&store).await, both);
        assert_eq!(unreached, Some(both[0]));

        // It holds neither any more, as one that started again does not. The
        // one it said nothing of is the last it is asked for.
        service.answers(true, Kill::NotHeld);
        tend(&store, &opus.locus, &mut unreached).await;
        let asked = [
            learns,
            line("kill", BOOT, &of(both[1])),
            line("kill", BOOT, &of(both[0])),
        ];
        assert_eq!(service.asked(), asked);
        assert_eq!(owed(&store).await, []);

        // One it ends is owed no more, under the start it last said.
        let third = left_open(&store, 3).await;
        opus.settle().await.unwrap();
        service.answers(true, Kill::Done);
        tend(&store, &opus.locus, &mut unreached).await;
        assert_eq!(service.asked(), [line("kill", BOOT, &of(third))]);
        assert_eq!(owed(&store).await, []);
        tend(&store, &opus.locus, &mut unreached).await;
        assert!(service.asked().is_empty());
    }

    /// One run the service never ends keeps no other waiting: the next is
    /// asked for in the same round and is owed no more, and the first is
    /// asked for again at every round after.
    #[tokio::test]
    async fn a_run_the_service_does_not_end_keeps_no_other_waiting() {
        for unsettled in [Kill::Lost, Kill::Disowned] {
            let service = Service::serve().await;
            let (opus, _clock) = opened(&service.url);
            let store = opus.sanctum.store().clone();
            let (first, second) = (left_open(&store, 1).await, left_open(&store, 2).await);
            opus.settle().await.unwrap();
            assert_eq!(owed(&store).await, [first, second]);
            let mut unreached = None;

            let of = |run: RunId| execution_id(store.home(), run);
            service.sticks_at(&of(first), unsettled);
            tend(&store, &opus.locus, &mut unreached).await;
            let killed: Vec<String> = service
                .asked()
                .into_iter()
                .filter(|asked| asked[0] == "kill")
                .map(|asked| asked[2].clone())
                .collect();
            assert_eq!(killed, [of(first), of(second)]);
            assert_eq!(owed(&store).await, [first]);

            tend(&store, &opus.locus, &mut unreached).await;
            let again = service.asked();
            assert_eq!(again.last().unwrap()[2], of(first));
            assert_eq!(owed(&store).await, [first]);
        }
    }

    /// A run whose kill the service says nothing to, while it says its start
    /// and ends the others, keeps no other waiting: the round ends at it, and
    /// the next begins after it. It is asked for again once the rest were.
    async fn the_next_is_ended_past_a_kill_that_is(unanswered: Kill) {
        let service = Service::serve().await;
        let (opus, _clock) = opened(&service.url);
        let store = opus.sanctum.store().clone();
        let runs = [
            left_open(&store, 1).await,
            left_open(&store, 2).await,
            left_open(&store, 3).await,
        ];
        opus.settle().await.unwrap();
        assert_eq!(owed(&store).await, runs);
        let of = |run: RunId| execution_id(store.home(), run);
        service.sticks_at(&of(runs[0]), unanswered);
        let killed = |service: &Service| -> Vec<String> {
            let asked = service.asked().into_iter();
            let kills = asked.filter(|asked| asked[0] == "kill");
            kills.map(|asked| asked[2].clone()).collect()
        };

        let mut unreached = None;
        tend(&store, &opus.locus, &mut unreached).await;
        assert_eq!(killed(&service), [of(runs[0])]);
        assert_eq!(
            (owed(&store).await, unreached),
            (runs.to_vec(), Some(runs[0]))
        );

        // The others first, and both are ended. Then the one it says nothing
        // to, which is still owed, and the first again the round after.
        tend(&store, &opus.locus, &mut unreached).await;
        assert_eq!(killed(&service), [of(runs[1]), of(runs[2]), of(runs[0])]);
        assert_eq!(
            (owed(&store).await, unreached),
            (vec![runs[0]], Some(runs[0]))
        );

        // It answers at last.
        service.sticks_at(&of(runs[0]), Kill::Done);
        tend(&store, &opus.locus, &mut unreached).await;
        assert_eq!(killed(&service), [of(runs[0])]);
        assert_eq!((owed(&store).await, unreached), (vec![], None));
    }

    #[tokio::test]
    async fn a_run_whose_kill_is_cut_off_keeps_no_other_waiting() {
        the_next_is_ended_past_a_kill_that_is(Kill::Drops).await;
    }

    /// Each kill it is left to wait for takes the five seconds a kill has.
    #[tokio::test]
    async fn a_run_whose_kill_is_never_answered_keeps_no_other_waiting() {
        the_next_is_ended_past_a_kill_that_is(Kill::Stalls).await;
    }
}
