// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What each host call of an open attempt is answered.
//!
//! A call is its attempt's only while the run has not ended, the attempt is
//! the one open, its runner is the one that attached, and whoever the run
//! answers to may still act: each is found so in the transaction of the
//! writer the call is answered in. What a manifest does not declare is
//! refused without asking anyone, and a guarded call that no standing
//! answer covers waits at a card of Sanctum's.

use std::net::{IpAddr, SocketAddr};
use std::sync::Arc;
use std::time::Duration;

use arca::{AthanorTx, HomeTx, Lane, ScopedRead, StoreError, WriteTx};
use compendium::{Compendium, Runnable};
use prima::dest::{Destination, HostPattern, Method, Scheme, Target};
use prima::digest::Digest;
use prima::json::{self, Members, Value, object};
use prima::locus::host_api::{
    AttachedRequest, Callback, End, MAX_ANSWER_BYTES, Pin, PinPurpose, PinRequest, read_attach,
    read_attached_fetch, read_egress_pin, read_fetch_artifact, read_outcome, read_push_deltas,
    read_record_denial, read_renew, read_runner_exited, read_take_rate,
};
use prima::locus::worker::{Assignment, TokenRefusal};
use prima::net::{self, Blocked, Verdict};
use prima::seal::sealed_len;
use prima::task::Token;
use prima::teller::{RequestHead, SendLimits};
use prima::{Actor, Class, Generation, Reason, Refusal, RunId, ScopeId, b64};
use sanctum::cards::{Allowed, Checked, Fact, Line, LineKind, To};
use sanctum::{Attach, Execution, Sanctum};

use crate::core::budget::Kind;
use crate::core::run::{Closed, Event};
use crate::core::{self, Asked, Standing, Url};
use crate::locus::host::{Answer, Call, NotSent};
use crate::locus::{chosen, now_ms, random, read_attempt_id};
use crate::rows::Known;
use crate::runs::{
    EXPIRED, Ending, LEASE_MS, RUN_ENDED, RUN_EVENTS, RUNNER_EXITED, RunEnd, UncertainPost, settle,
    settle_anywhere, undecided,
};
use crate::tables::OpusTables;
use crate::{Opus, rows};

/// How long a pin is good for.
const PIN_MS: u64 = 30_000;
/// The longest one wait for a person's answer is held open.
const MAX_WAIT_MS: u64 = 20_000;
/// The most one event spans, and how many a run may say.
const MAX_EVENT_BYTES: usize = 64 * 1024;
pub(crate) const MAX_EVENTS: u64 = Kind::Emits.most().spent;

/// How long a call may take to be decided: what the keeper waits for its
/// answer (`host_api.json`'s `timeouts_ms`).
const CALL_WITHIN: Duration = Duration::from_secs(30);

/// What the teller answered a request it was handed, or none when nobody
/// can say whether the request was sent: the teller said so itself, or said
/// nothing within `within` or before whoever asked was `gone`. The request is
/// let go of either way.
async fn handed_over(
    send: impl Future<Output = Result<sanctum::Attached, Refusal>>,
    within: Duration,
    gone: &Token,
) -> Option<Result<sanctum::Attached, NotSent>> {
    let sent = tokio::select! {
        sent = tokio::time::timeout(within, send) => sent,
        () = gone.cancelled() => return None,
    };
    match sent {
        Ok(Ok(response)) => Some(Ok(response)),
        Err(_) => None,
        // Any other class is of a request that surely did not go out, that
        // of one the teller ran out of time for too.
        Ok(Err(why)) if why.class == Class::Uncertain => None,
        Ok(Err(why)) => Some(Err(NotSent {
            kind: "request_failed",
            message: why.message.into_owned(),
        })),
    }
}

/// The attempt is no longer the one open, or is another runner's.
const LOST: &str = "lost";
/// The run ended, and nothing more is asked of it.
const ENDED: &str = "ended";

const TOO_LARGE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("output_too_large"),
    "What it returned is larger than it may return.",
);
const GUEST_FAILED: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("run_failed"),
    "It did not finish.",
);
const UNANSWERED_FOR: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("authority_ended"),
    "Whoever started this may no longer run it.",
);
const GUEST_REFUSED: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("call_refused"),
    "It could not be called that way.",
);

/// Why a call's attempt is not its own.
enum Gone {
    /// It is not the one open, is another runner's, or nobody answers for
    /// its run any more.
    Lost,
    /// The run ended.
    Ended,
    /// The home could not say.
    Failed(Refusal),
}

impl From<StoreError> for Gone {
    fn from(why: StoreError) -> Self {
        Self::Failed(why.into())
    }
}

impl From<Refusal> for Gone {
    fn from(why: Refusal) -> Self {
        Self::Failed(why)
    }
}

/// Why a call goes no further in its transaction: it has its answer, which
/// is given once the transaction has committed, or the home could not
/// decide it, and nothing the transaction did is kept.
enum Halt {
    Answered(Answer),
    Failed(Refusal),
}

impl From<Gone> for Halt {
    fn from(gone: Gone) -> Self {
        match gone {
            Gone::Lost => Self::Answered(Answer::refused(LOST)),
            Gone::Ended => Self::Answered(Answer::refused(ENDED)),
            Gone::Failed(why) => Self::Failed(why),
        }
    }
}

impl From<StoreError> for Halt {
    fn from(why: StoreError) -> Self {
        Self::Failed(why.into())
    }
}

impl From<Refusal> for Halt {
    fn from(why: Refusal) -> Self {
        Self::Failed(why)
    }
}

type Step<T> = Result<T, Halt>;

fn answered<T>(answer: Answer) -> Step<T> {
    Err(Halt::Answered(answer))
}

/// The attempt a verified call is of, in the opening that answers it.
#[derive(Clone)]
struct Of {
    sanctum: Arc<Sanctum>,
    compendium: Arc<Compendium>,
    /// The opening and the generation the call's header named.
    member: String,
    generation: u64,
    scope: ScopeId,
    run: RunId,
    fence: Generation,
    runner: String,
}

/// An attempt found live in one transaction of the writer, with the rows
/// its run may reach there.
struct Live<'t, 'x> {
    home: HomeTx<'t, 'x, OpusTables>,
    /// The athanor of whoever the run answers to, entered for this attempt.
    rows: AthanorTx<'t, 'x>,
    attempt: rows::Live,
    /// What it runs, at its version, and whom it is counted with.
    run: rows::Run,
}

impl Live<'_, '_> {
    /// What the run runs, as its athanor holds that version: a version is
    /// never changed, so it is what the run was admitted with.
    fn runnable(&self, of: &Of) -> Result<Runnable, Refusal> {
        of.compendium
            .entries()
            .runnable(&self.rows, &self.run.entry)
    }
}

impl Of {
    /// The attempt, in a transaction of the opening the call named, while
    /// it is live, its runner's, and answered for. One that only claims
    /// the attempt has not attached yet.
    ///
    /// The transaction is the proof that this process still holds the home:
    /// a call that comes after it is lost reaches no row. In it the attempt
    /// is the one its row says is open and held in time, and Sanctum finds
    /// the run's person, and the standing that started it, still entitled
    /// to their athanor for this very attempt. No session is asked: a
    /// browser that signed out ends nothing it began. A run nobody answers
    /// for any more, or that nobody holds, is ended here, which the
    /// transaction commits with the call's answer.
    fn live<'t, 'x>(&self, tx: &'t WriteTx<'x>, claiming: bool) -> Result<Live<'t, 'x>, Gone> {
        let store = self.sanctum.store();
        let named = store.activation().to_string() == self.member
            && store.generation().get() == self.generation;
        if !named {
            return Err(Gone::Lost);
        }
        let home = tx.home::<OpusTables>();
        let Some(attempt) = rows::live(&home, self.run)? else {
            return Err(Gone::Lost);
        };
        if attempt.ended {
            return Err(Gone::Ended);
        }
        let held = match &attempt.runner {
            None => claiming,
            Some(runner) => *runner == self.runner,
        };
        if attempt.generation != self.fence || attempt.opening != self.member || !held {
            return Err(Gone::Lost);
        }
        if attempt.lapsed(tx.now().0) {
            self.ends(tx, &RunEnd::Failed(EXPIRED))?;
            return Err(Gone::Ended);
        }
        let claim = Execution::Run {
            run: self.run,
            attempt: self.fence,
        };
        let entered = self
            .sanctum
            .enter_execution(tx, attempt.person, claim, attempt.standing);
        let grant = match entered {
            Ok(grant) => grant,
            // The home could not say, which ends nothing.
            Err(why) if undecided(&why) => return Err(Gone::Failed(why)),
            Err(_) => {
                self.ends(tx, &RunEnd::Failed(UNANSWERED_FOR))?;
                return Err(Gone::Lost);
            }
        };
        let rows = tx.athanor(&grant);
        let run = rows::run(&rows, self.run)?;
        let Some(run) = run.filter(|_| rows.scope() == self.scope) else {
            return Err(Gone::Lost);
        };
        let event = if claiming { Event::Attach } else { Event::Call };
        let stands = rows::attempt(&rows, self.run, self.fence)?;
        let Some(next) = stands.state.step(event) else {
            return Err(Gone::Lost);
        };
        if next != stands.state {
            rows::set_attempt(&rows, self.run, self.fence, next)?;
        }
        Ok(Live {
            home,
            rows,
            attempt,
            run,
        })
    }

    /// Ends the run, and owes its worker service the word.
    fn ends(&self, tx: &WriteTx<'_>, end: &RunEnd) -> Result<(), Refusal> {
        settle_anywhere(&self.sanctum, tx, self.run, end, Ending::HERE).map(drop)
    }

    /// Whether the attempt is held by a runner that is not this call's.
    fn claimed_by_another(&self, tx: &WriteTx<'_>) -> Result<bool, StoreError> {
        let attempt = rows::live(&tx.home::<OpusTables>(), self.run)?;
        Ok(attempt.is_some_and(|attempt| {
            let another = attempt.runner.is_some_and(|runner| runner != self.runner);
            another && attempt.generation == self.fence
        }))
    }

    /// What this very close was answered when it was first posted, by the
    /// runner that closed the attempt. Any other close of an ended run is
    /// answered as one that ended.
    fn closed_as(
        &self,
        tx: &WriteTx<'_>,
        posted: Digest,
        end: &End,
    ) -> Result<Option<Answer>, StoreError> {
        let Some(attempt) = rows::live(&tx.home::<OpusTables>(), self.run)? else {
            return Ok(None);
        };
        let its_runner = attempt.runner.as_deref() == Some(self.runner.as_str());
        let same = attempt.generation == self.fence && attempt.opening == self.member && its_runner;
        let closed = attempt
            .closed
            .filter(|(outcome, _)| *outcome == posted && same);
        Ok(closed.map(|(_, too_large)| closed_answer(end, too_large)))
    }
}

/// What a close is answered: what its runner posted, or that it returned
/// more than it may.
fn closed_answer(end: &End, too_large: bool) -> Answer {
    if too_large {
        let message = "the output exceeds the node's response size";
        let fields = [("message".to_owned(), Value::from(message))];
        return Answer::Refused {
            error: "failed",
            fields: fields.into(),
        };
    }
    match end {
        End::Completed { output } => Answer::Ok(output.clone()),
        End::Failed { error, .. } | End::Refused { error } => Answer::Ok(error.as_str().into()),
    }
}

/// Whether a reagent of `bytes` bytes reaches its runner: `fetch_artifact`
/// answers it as base64 in one sealed answer, which the keeper reads to a
/// bound.
pub(crate) fn deliverable(bytes: usize) -> bool {
    let encoded = bytes.div_ceil(3) * 4;
    // The answer's own members around it.
    sealed_len(encoded + 64) <= MAX_ANSWER_BYTES
}

/// What an attached request is admitted with.
struct Admitted {
    allowed: Allowed,
    placement: prima::teller::Placement,
    limits: prima::locus::authority::Limits,
}

/// The name a refusal by a guarded call's number carries.
fn by_number(error: &'static str, ask_no: u64) -> Answer {
    Answer::refused(error).with("ask_no", ask_no.into())
}

/// What a number that needs no new decision is answered, or the pin it
/// already holds.
fn standing_answer(standing: &Standing, ask_no: u64) -> Option<Answer> {
    Some(match standing {
        Standing::Waiting => by_number("asked", ask_no),
        Standing::Denied => by_number("line_denied", ask_no),
        Standing::Spent => by_number("spent", ask_no),
        Standing::Mismatch => by_number("call_mismatch", ask_no),
        Standing::Decide | Standing::Allowed(_) => return None,
    })
}

/// What an address is refused as, to the runner that asked for its pin.
fn blocked(addresses: &[(IpAddr, Verdict)]) -> &'static str {
    let metadata =
        |(_, verdict): &(IpAddr, Verdict)| matches!(verdict, Verdict::Refused(Blocked::Metadata));
    if addresses.is_empty() {
        "resolution"
    } else if addresses.iter().any(metadata) {
        "metadata"
    } else {
        "denied"
    }
}

fn method_of(name: &str) -> Option<Method> {
    Some(match name.to_ascii_uppercase().as_str() {
        "GET" => Method::Get,
        "HEAD" => Method::Head,
        "POST" => Method::Post,
        "PUT" => Method::Put,
        "PATCH" => Method::Patch,
        "DELETE" => Method::Delete,
        "OPTIONS" => Method::Options,
        _ => return None,
    })
}

fn method_name(method: Method) -> &'static str {
    match method {
        Method::Get => "GET",
        Method::Head => "HEAD",
        Method::Post => "POST",
        Method::Put => "PUT",
        Method::Patch => "PATCH",
        Method::Delete => "DELETE",
        Method::Options => "OPTIONS",
    }
}

impl Opus {
    /// One transaction of the writer.
    async fn write<T: Send + 'static>(
        &self,
        f: impl FnOnce(&WriteTx<'_>) -> Result<T, Refusal> + Send + 'static,
    ) -> Result<T, Refusal> {
        self.sanctum.store().write(Lane::Normal, f).await
    }

    /// `f`, in a transaction of the writer: what it came to, or the answer
    /// it stopped at. Either is had only once the transaction has
    /// committed, with everything `f` wrote. Where it does not commit, or
    /// `f` could not decide, nothing it wrote is kept, and the call is
    /// answered as one the home could not take.
    async fn step<T: Send + 'static>(
        &self,
        f: impl FnOnce(&WriteTx<'_>) -> Step<T> + Send + 'static,
    ) -> Result<T, Answer> {
        let done = self.write(move |tx| match f(tx) {
            Ok(done) => Ok(Ok(done)),
            Err(Halt::Answered(answer)) => Ok(Err(answer)),
            Err(Halt::Failed(why)) => Err(why),
        });
        done.await
            .unwrap_or_else(|_| Err(Answer::refused("unavailable")))
    }

    /// `f`'s answer, made in a transaction of the writer.
    async fn answered(
        &self,
        f: impl FnOnce(&WriteTx<'_>) -> Step<Answer> + Send + 'static,
    ) -> Answer {
        match self.step(f).await {
            Ok(answer) | Err(answer) => answer,
        }
    }

    /// Answers one verified call of a runner, within what the keeper waits
    /// for an answer: nothing a call waits for is waited for past it. A
    /// request that carries a credential bounds itself, since giving it up
    /// before the teller is asked and after are not the same answer.
    pub(crate) async fn host_call(&self, call: Call) -> Answer {
        if call.callback == Callback::AttachedFetch {
            return self.decided(call).await;
        }
        let decided = tokio::time::timeout(CALL_WITHIN, self.decided(call));
        decided
            .await
            .unwrap_or_else(|_| Answer::refused("unavailable"))
    }

    async fn decided(&self, call: Call) -> Answer {
        let store = self.sanctum.store();
        let home = store.home();
        let attempt = &call.fields.attempt;
        let named = read_attempt_id(home, &attempt.attempt);
        let scope = prima::locus::instance::decode(&attempt.athanor_id).ok();
        let scope = scope
            .and_then(|(of, local)| (of == home).then(|| ScopeId::parse(local).ok()).flatten());
        let (Some((run, fence)), Some(scope)) = (named, scope) else {
            return Answer::refused(LOST);
        };
        let Some(generation) = Generation::new(fence) else {
            return Answer::refused(LOST);
        };
        if attempt.fence != fence || attempt.execution_id != crate::locus::execution_id(home, run) {
            return Answer::refused(LOST);
        }
        let of = Of {
            sanctum: self.sanctum.clone(),
            compendium: self.compendium.clone(),
            member: call.fields.member.clone(),
            generation: attempt.generation,
            scope,
            run,
            fence: generation,
            runner: call.fields.runner.clone(),
        };
        let args = &call.args;
        let unread = || Answer::refused("malformed");
        let live = |answer: Answer| {
            let at = of.clone();
            self.answered(move |tx| {
                at.live(tx, false)?;
                Ok(answer)
            })
        };
        match call.callback {
            Callback::Attach => match read_attach(args) {
                Some(token) => self.attach(of, &call, &token).await,
                None => unread(),
            },
            Callback::Renew => match read_renew(args) {
                Some(attempts) => {
                    let own = attempt.attempt.clone();
                    self.answered(move |tx| Self::renew(tx, &of, &own, &attempts))
                        .await
                }
                None => unread(),
            },
            Callback::FetchArtifact => match read_fetch_artifact(args) {
                Some(digest) => self.fetch_artifact(of, digest).await,
                None => unread(),
            },
            Callback::TakeRate => match read_take_rate(args) {
                Some(bucket) => {
                    self.answered(move |tx| Self::take_rate(tx, &of, &bucket))
                        .await
                }
                None => unread(),
            },
            Callback::EgressPin => match read_egress_pin(args) {
                Some(request) => self.egress_pin(of, request).await,
                None => unread(),
            },
            Callback::AttachedFetch => match read_attached_fetch(args) {
                Some(request) => self.attached_fetch(of, request, &call.gone).await,
                None => unread(),
            },
            Callback::QuestionWait => self.question_wait(&of, args).await,
            Callback::PushDeltas => match read_push_deltas(args) {
                Some(deltas) => {
                    let events = deltas.into_iter().map(|delta| delta.event).collect();
                    self.push_deltas(of, events).await
                }
                None => unread(),
            },
            Callback::Complete | Callback::Fail => match read_outcome(call.callback, args) {
                Some(outcome) if outcome.attempt == attempt.attempt => {
                    let posted = json::write(&Value::Object(args.clone()));
                    let posted = Digest::of(posted.as_bytes());
                    self.close(of, posted, outcome.end, outcome.uncertain).await
                }
                _ => unread(),
            },
            Callback::RecordDenial => match read_record_denial(args) {
                Some(denial) => {
                    let event = object([("denied", denial.kind.as_str().into())]);
                    match self.push_deltas(of, vec![json::write(&event)]).await {
                        Answer::Ok(_) => Answer::Ok(Value::Bool(true)),
                        refused => refused,
                    }
                }
                None => unread(),
            },
            Callback::ReleaseChild => live(Answer::Ok(Value::Bool(true))).await,
            // Neither reagent this release runs declares storage, a secret
            // it may read, a question, a child or a tool, and what a
            // manifest does not declare is refused without asking.
            Callback::Storage => {
                live(Answer::guest("storage_denied", "No storage is declared.")).await
            }
            Callback::SecretGet => {
                let field = args.get("field").and_then(Value::as_text);
                let field = field.unwrap_or_default().to_owned();
                self.answered(move |tx| Self::secret_get(tx, &of, &field))
                    .await
            }
            Callback::OauthToken => live(Answer::guest("denied", "No provider is declared.")).await,
            Callback::AdmitChild | Callback::ToolCall => {
                live(Answer::guest("denied", "Nothing to call is declared.")).await
            }
            Callback::QuestionAsk => {
                let none = object([("none", "invalid".into())]);
                live(Answer::Ok(object([("answer", none)]))).await
            }
            // A worker service's reports come under its own key.
            Callback::RunnerExited | Callback::ReportEvents => unread(),
        }
    }

    /// The runner claims the attempt its assignment names.
    async fn attach(&self, of: Of, call: &Call, token: &prima::locus::worker::Token) -> Answer {
        let Ok(endpoint) = self.locus.endpoint() else {
            return Answer::refused("unavailable");
        };
        let assignment = match Assignment::verify(token, &endpoint.root.assign_key(), now_ms()) {
            Ok(assignment) => assignment,
            Err(why) => {
                return Answer::refused(match why {
                    TokenRefusal::Malformed => "malformed",
                    TokenRefusal::BadMac => "bad_mac",
                    TokenRefusal::UnknownVersion => "unknown_version",
                    TokenRefusal::ClaimExpired => "claim_expired",
                });
            }
        };
        if assignment.attempt != call.fields.attempt || assignment.boot != call.fields.boot {
            return Answer::refused("malformed");
        }
        self.answered(move |tx| {
            let lease_until = tx.now().0 + LEASE_MS;
            match of.live(tx, true) {
                Ok(live) => {
                    // From here it is its runner's, for as long as it renews.
                    if live.attempt.runner.is_none() {
                        rows::claim(&live.home, of.run, &of.runner, lease_until)?;
                        let runs = rows::Told::State("running", None);
                        rows::tell(&live.rows, of.run, &runs)?;
                        live.home.signal(RUN_EVENTS);
                    }
                    Ok(Answer::Ok(object([])))
                }
                // Another runner holds the claim.
                Err(Gone::Lost) if of.claimed_by_another(tx)? => Ok(Answer::refused("replayed")),
                Err(gone) => Err(gone.into()),
            }
        })
        .await
    }

    /// The attempts a runner still holds: its own until its lease's new
    /// end, and any other lost.
    fn renew(tx: &WriteTx<'_>, of: &Of, own: &str, attempts: &[String]) -> Step<Answer> {
        let live = of.live(tx, false)?;
        // The attempt is its runner's for one lease more from now.
        rows::renew(&live.home, of.run, tx.now().0 + LEASE_MS)?;
        let lease = object([("lease_until", (now_ms() + LEASE_MS).into())]);
        let held = attempts.iter().map(|attempt| {
            let answer = if attempt == own {
                lease.clone()
            } else {
                LOST.into()
            };
            (attempt.clone(), answer)
        });
        Ok(Answer::Ok(Value::Object(held.collect())))
    }

    /// The bytes of the reagent the run was admitted with. They are read once
    /// the attempt was found to be its runner's, outside its transaction.
    async fn fetch_artifact(&self, of: Of, digest: Digest) -> Answer {
        let entries = of.compendium.entries();
        let named = self.step(move |tx| Ok(of.live(tx, false)?.runnable(&of)?.artifact));
        match named.await {
            Ok(artifact) if artifact.digest != digest => Answer::refused("not_found"),
            Ok(artifact) => match entries.artifact(&artifact).await {
                Ok(bytes) => Answer::Ok(b64::encode(&bytes).as_str().into()),
                Err(_) => Answer::refused("unavailable"),
            },
            Err(answer) => answer,
        }
    }

    /// One use of a bucket of the run's rate.
    fn take_rate(tx: &WriteTx<'_>, of: &Of, bucket: &str) -> Step<Answer> {
        let live = of.live(tx, false)?;
        let limits = live.runnable(of)?.limits;
        Ok(
            if rows::take(&live.rows, of.run, bucket, &limits, now_ms())? {
                Answer::Ok(Value::Bool(true))
            } else {
                Answer::guest("rate_limited", &format!("The rate for {bucket} is spent."))
            },
        )
    }

    /// Asks Sanctum about one guarded call, once, and writes down what its
    /// number has come to: the permission it was given, if it was given one
    /// now, and the pin its number already holds. A number that needs no
    /// decision is answered as it stands.
    #[expect(clippy::too_many_arguments, reason = "one guarded call, whole")]
    fn decide(
        tx: &WriteTx<'_>,
        of: &Of,
        live: &Live<'_, '_>,
        runnable: &Runnable,
        ask_no: u64,
        digest: Digest,
        kind: LineKind,
        facts: Vec<Fact>,
    ) -> Step<(Option<Allowed>, Option<Pin>)> {
        let line = rows::line(&live.rows, of.run, ask_no)?;
        let standing = core::standing(line.as_ref(), digest);
        if let Some(answer) = standing_answer(&standing, ask_no) {
            return answered(answer);
        }
        if let Standing::Allowed(pin) = standing {
            return Ok((None, pin));
        }
        let line = Line {
            by: Actor::Run {
                id: of.run,
                principal: live.attempt.person,
            },
            fence: of.fence,
            number: ask_no,
            manifest: runnable.manifest,
            entry: Some(runnable.entry.clone()),
            digest,
            kind,
            facts,
        };
        let (state, allowed) = match of.sanctum.cards().check(tx, line)? {
            Checked::Allowed(allowed) => (Asked::Allowed(None), Ok(allowed)),
            Checked::Asked(card) => (Asked::Open(card), Err(by_number("asked", ask_no))),
            Checked::Refused(_) => (Asked::Denied, Err(by_number("line_denied", ask_no))),
        };
        if let Asked::Open(card) = state {
            let waits = rows::Told::State("parked", Some(card));
            rows::tell(&live.rows, of.run, &waits)?;
        }
        rows::decide(&live.rows, of.run, ask_no, &core::Line { digest, state })?;
        live.home.signal(RUN_EVENTS);
        match allowed {
            Ok(allowed) => Ok((Some(allowed), None)),
            Err(answer) => answered(answer),
        }
    }

    /// The addresses `url`'s host is at, each as the one rule judges it.
    async fn judged(&self, url: &Url) -> Vec<(IpAddr, Verdict)> {
        let Ok(endpoint) = self.locus.endpoint() else {
            return Vec::new();
        };
        let addresses = match url.literal() {
            Some(address) => vec![address],
            None => self.names.lookup(url.name()).await,
        };
        endpoint.egress.judge(url.name(), addresses)
    }

    /// May this URL be requested, and at which address?
    async fn egress_pin(&self, of: Of, request: PinRequest) -> Answer {
        let Some(url) = Url::parse(&request.url) else {
            return Answer::refused("malformed");
        };
        let (purpose, from) = match &request.purpose {
            PinPurpose::Fetch => ("fetch", None),
            PinPurpose::Stream => ("stream", None),
            PinPurpose::Redirect { from } => ("redirect", Some(from.clone())),
        };
        let ask_no = request.ask_no;
        let bound = format!(
            "{purpose}\n{}\n{}",
            from.clone().unwrap_or_default(),
            url.form()
        );
        let digest = Digest::of(bound.as_bytes());
        if request.recheck {
            return self.recheck_pin(of, ask_no, digest).await;
        }
        let (at, asked) = (of.clone(), url.clone());
        let decided = self.step(move |tx| {
            let live = at.live(tx, false)?;
            let runnable = live.runnable(&at)?;
            let egress = &runnable.egress;
            let reached = egress.schemes.iter().any(|scheme| scheme == asked.scheme)
                && net::domain_allowed(asked.name(), &egress.domains);
            if !reached {
                return answered(Answer::refused("domain"));
            }
            if let Some(from) = from {
                match rows::pinned(&live.rows, at.run, &from)? {
                    None => return answered(Answer::refused("malformed")),
                    // A hop elsewhere would carry the request's credentials
                    // there.
                    Some(first) if !first.same_origin(&asked) => {
                        return answered(Answer::refused("redirect_credentials"));
                    }
                    Some(_) => {}
                }
            }
            let kind = LineKind::Http {
                host: asked.name().to_owned(),
            };
            let facts = vec![Fact {
                label: "Address".to_owned(),
                value: asked.host.clone(),
                untrusted: true,
            }];
            Self::decide(tx, &at, &live, &runnable, ask_no, digest, kind, facts)
        });
        let held = match decided.await {
            // The permission of a request that carries nothing is used here.
            Ok((_, held)) => held,
            Err(answer) => return answer,
        };
        // A retry after a lost answer is answered the pin it was given.
        if let Some(pin) = held.filter(|pin| pin.expires_at > now_ms()) {
            return Answer::Ok(pin.to_json());
        }
        let judged = self.judged(&url).await;
        let Some(address) = chosen(&judged) else {
            return Answer::refused(blocked(&judged));
        };
        let Ok(id) = random::<9>() else {
            return Answer::refused("unavailable");
        };
        let pin = Pin {
            id: format!("pin_{}", b64::encode_url(&id)),
            ask_no,
            scheme: url.scheme.to_owned(),
            host: url.host.clone(),
            address: SocketAddr::new(address, url.port),
            expires_at: now_ms() + PIN_MS,
        };
        self.answered(move |tx| {
            let now = now_ms();
            let live = of.live(tx, false)?;
            // Spent or settled otherwise while the host was looked up.
            let spent = || Ok(by_number("spent", ask_no));
            let Some(line) = rows::line(&live.rows, of.run, ask_no)? else {
                return spent();
            };
            // The first address a number was pinned to is its pin: a call
            // that looked the host up beside it is answered that.
            let pin = match line.state {
                Asked::Allowed(Some(first)) if first.expires_at > now => first,
                Asked::Allowed(_) => {
                    rows::pin_to(&live.rows, of.run, &pin, &url)?;
                    let state = Asked::Allowed(Some(pin.clone()));
                    let digest = line.digest;
                    rows::decide(&live.rows, of.run, ask_no, &core::Line { digest, state })?;
                    pin
                }
                _ => return spent(),
            };
            Ok(Answer::Ok(pin.to_json()))
        })
        .await
    }

    /// The keeper asks again about a pin as it connects. Nothing is looked
    /// up: in one transaction the number is found allowed and holding a pin
    /// for this very request, and is spent. It is answered that pin, once.
    async fn recheck_pin(&self, of: Of, ask_no: u64, digest: Digest) -> Answer {
        self.answered(move |tx| {
            let now = now_ms();
            let live = of.live(tx, false)?;
            let line = rows::line(&live.rows, of.run, ask_no)?;
            let standing = core::standing(line.as_ref(), digest);
            // No pin was approved for it, or the one that was has run out:
            // there is nothing to connect to.
            let nothing = Answer::refused("denied");
            let pin = match standing {
                Standing::Allowed(Some(pin)) if pin.expires_at > now => pin,
                Standing::Allowed(Some(_)) => return Ok(nothing),
                other => return Ok(standing_answer(&other, ask_no).unwrap_or(nothing)),
            };
            let state = Asked::Spent;
            rows::decide(&live.rows, of.run, ask_no, &core::Line { digest, state })?;
            Ok(Answer::Ok(pin.to_json()))
        })
        .await
    }

    /// A request whose credential the home attaches: decided, and then
    /// sent by the teller with the key in the place its manifest names.
    /// Nothing is looked up before its person has allowed it, and nothing is
    /// sent for a runner that is `gone`.
    async fn attached_fetch(&self, of: Of, request: AttachedRequest, gone: &Token) -> Answer {
        let call_id = request.call_id.clone();
        let named = |answer: Answer| answer.with("call_id", call_id.as_str().into());
        for (name, _) in &request.headers {
            if net::is_credential(name) {
                let message = "A request that names a connection carries no credential header.";
                return named(Answer::guest("credential_header_refused", message));
            }
            if net::is_framing_or_override(name) {
                let message = format!("A request may not set the header {name}.");
                return named(Answer::guest("invalid_request", &message));
            }
        }
        let Some(url) = Url::parse(&request.url) else {
            return named(Answer::refused("malformed"));
        };
        let method = method_name(request.method);
        let ask_no = request.ask_no;
        let mut bound = format!(
            "attached\n{}\n{method}\n{}\n{}\n",
            request.connection,
            url.form(),
            if request.stream { "stream" } else { "fetch" },
        );
        for (name, value) in &request.headers {
            bound.push_str(&format!("{name}: {value}\n"));
        }
        bound.push_str(&Digest::of(&request.body).to_string());
        let digest = Digest::of(bound.as_bytes());
        let (at, asked) = (of.clone(), url.clone());
        let (connection, verb) = (request.connection.clone(), request.method);
        let decided = self.step(move |tx| {
            let live = at.live(tx, false)?;
            let runnable = live.runnable(&at)?;
            let need = runnable.needs.iter().find(|need| need.name == connection);
            let attached = need.and_then(|need| Some((need.attach.clone()?, need)));
            let Some((placement, need)) = attached else {
                let message = "No credential is declared under that name.";
                return answered(Answer::guest("connection_not_granted", message));
            };
            // Where the key may go is what its manifest names and nothing
            // more.
            let hosts = need.hosts.iter();
            let methods = runnable.egress.methods.iter();
            let destination = Destination {
                hosts: hosts
                    .filter_map(|host| HostPattern::parse(host).ok())
                    .collect(),
                scheme: Scheme::Https,
                port: 443,
                methods: methods.filter_map(|name| method_of(name)).collect(),
                paths: Vec::new(),
            };
            let target = Target {
                scheme: Scheme::Https,
                host: asked.name(),
                port: asked.port,
                method: verb,
                path: asked.path(),
            };
            let reached = runnable.egress.allows(asked.scheme, asked.name(), method);
            if !reached || asked.scheme != "https" || !destination.covers(&target) {
                let message = "The credential is not sent there.";
                return answered(Answer::guest("domain_blocked", message));
            }
            let kind = LineKind::Credential {
                need: need.name.clone(),
                destination,
                to: To {
                    method: verb,
                    host: asked.name().to_owned(),
                    path: asked.path().to_owned(),
                },
            };
            let fact = |label: &str, value: &str, untrusted| Fact {
                label: label.to_owned(),
                value: value.to_owned(),
                untrusted,
            };
            let facts = vec![
                fact("Credential", &need.name, false),
                fact("Address", &asked.host, true),
            ];
            let decided = Self::decide(tx, &at, &live, &runnable, ask_no, digest, kind, facts)?;
            // A permission is not kept from one call to the next.
            let (Some(allowed), _) = decided else {
                return answered(by_number("spent", ask_no));
            };
            // The permission is used by the request it was given for: its
            // number answers nothing more, and the request is one of the
            // run's rate, which the keeper leaves to the home to count.
            let state = Asked::Spent;
            rows::decide(&live.rows, at.run, ask_no, &core::Line { digest, state })?;
            let bucket = format!("http:{}", runnable.entry);
            if !rows::take(&live.rows, at.run, &bucket, &runnable.limits, now_ms())? {
                let message = format!("The rate for {bucket} is spent.");
                return answered(Answer::guest("rate_limited", &message));
            }
            Ok(Admitted {
                allowed,
                placement,
                limits: runnable.limits,
            })
        });
        let post = UncertainPost {
            op: "fetch".to_owned(),
            key: call_id.clone(),
        };
        // Everything before the teller is asked is bounded as any call is,
        // and a call given up here has sent nothing.
        let ready = async {
            let Admitted {
                allowed,
                placement,
                limits,
            } = decided.await?;
            // Allowed, and only now looked up. The teller dials what the home
            // pins: a public address, or a private one of a host the operator
            // listed.
            let judged = self.judged(&url).await;
            let Some(address) = chosen(&judged) else {
                let kind = match blocked(&judged) {
                    "resolution" => "dns_error",
                    _ => "private_ip_blocked",
                };
                return Err(Answer::guest(
                    kind,
                    "That address is not one CYFR sends to.",
                ));
            };
            let timeout = prima::locus::authority::parse_duration(&limits.timeout);
            let timeout = timeout.and_then(|ms| u64::try_from(ms).ok());
            let timeout_ms = timeout.unwrap_or(30_000);
            let attach = Attach {
                line: digest,
                head: RequestHead {
                    method: request.method,
                    url: url.form(),
                    headers: request.headers,
                },
                address: SocketAddr::new(address, url.port),
                placement,
                field: None,
                limits: SendLimits {
                    request_bytes: limits.max_request_size,
                    response_bytes: limits.max_response_size,
                    timeout_ms,
                },
                body: request.body,
            };
            // The lookup took its time, and in it the run may have ended, or
            // whoever it answers to may have lost the right to it: the
            // credential is handed over only for an attempt that a
            // transaction of the writer finds live now, and that commits.
            // That transaction is the one that holds the home's lease.
            // It is written down there as sent, since it is from here on that
            // nobody can take it back: a home that goes away meanwhile finds
            // it so.
            let (at, post) = (of.clone(), post.clone());
            let still = self.step(move |tx| {
                let live = at.live(tx, false)?;
                Ok(rows::posted(&live.rows, at.run, &post, Known::Sent)?)
            });
            still.await?;
            Ok((allowed, attach, timeout_ms))
        };
        let ready = tokio::time::timeout(CALL_WITHIN, ready).await;
        let (allowed, attach, timeout_ms) = match ready {
            Ok(Ok(ready)) => ready,
            Ok(Err(answer)) => return named(answer),
            Err(_) => return named(Answer::refused("unavailable")),
        };
        if gone.is_cancelled() {
            self.came(&of, post, Known::Answered).await;
            return named(Answer::refused(LOST));
        }
        // From here the request may be on its way. It is waited for as long
        // as it may take, and its body is read no longer than that.
        let within = Duration::from_millis(timeout_ms);
        let until = tokio::time::Instant::now() + within;
        let send = self.sanctum.custody().send(allowed, attach);
        match handed_over(send, within, gone).await {
            Some(sent) => {
                self.came(&of, post, Known::Answered).await;
                Answer::Frames {
                    call_id,
                    sent,
                    until,
                }
            }
            // Nobody can say whether it was sent: the run keeps that, however
            // it ends, and the runner is told so, and never that it was not.
            None => {
                self.came(&of, post, Known::Unknown).await;
                named(Answer::refused(LOST))
            }
        }
    }

    /// Writes down what is `known` of `post` once it is over. A run that ended
    /// meanwhile keeps it as it was sent, which says that nobody knows:
    /// whoever was to be told is gone.
    async fn came(&self, of: &Of, post: UncertainPost, known: Known) {
        let at = of.clone();
        let told = self.step(move |tx| {
            let live = at.live(tx, false)?;
            Ok(rows::posted(&live.rows, at.run, &post, known)?)
        });
        drop(told.await);
    }

    /// Waits for the person's answer to the call under a number, as long
    /// as the runner says and no longer than one wait is held.
    async fn question_wait(&self, of: &Of, args: &Members) -> Answer {
        let number = |name: &str| args.get(name).and_then(Value::as_integer);
        let (Some(ask_no), Some(wait), 2) = (number("ask_no"), number("max_wait_ms"), args.len())
        else {
            return Answer::refused(LOST);
        };
        let until = tokio::time::Instant::now() + Duration::from_millis(wait.min(MAX_WAIT_MS));
        // Whatever is settled or ended from here on, once it has committed,
        // wakes this wait.
        let store = self.sanctum.store();
        let (mut said, mut ended) = (store.signal(RUN_EVENTS), store.signal(RUN_ENDED));
        loop {
            let at = of.clone();
            let state = self.step(move |tx| {
                let live = at.live(tx, false)?;
                let line = rows::line(&live.rows, at.run, ask_no)?;
                Ok(line.map(|line| line.state))
            });
            let answer = match state.await {
                Err(answer) => return answer,
                Ok(None) => return Answer::refused(LOST),
                Ok(Some(Asked::Open(_))) => None,
                Ok(Some(Asked::Answered { allowed: false } | Asked::Denied)) => Some("denied"),
                Ok(Some(Asked::Answered { allowed: true } | Asked::Allowed(_) | Asked::Spent)) => {
                    Some("allowed")
                }
            };
            if let Some(answer) = answer {
                return Answer::Ok(object([("answer", answer.into())]));
            }
            let woken = async {
                tokio::select! {
                    changed = said.changed() => changed.is_ok(),
                    changed = ended.changed() => changed.is_ok(),
                }
            };
            // A home that says nothing more is waited on no longer.
            if !matches!(tokio::time::timeout_at(until, woken).await, Ok(true)) {
                return Answer::Ok(object([("pending", Value::Bool(true))]));
            }
        }
    }

    /// What a field's value is answered: none of this release's reagents
    /// may read one.
    fn secret_get(tx: &WriteTx<'_>, of: &Of, field: &str) -> Step<Answer> {
        let live = of.live(tx, false)?;
        let runnable = live.runnable(of)?;
        let attached = runnable.needs.iter().any(|need| need.attach.is_some());
        Ok(if attached {
            Answer::guest("disclosure_refused", field)
        } else {
            Answer::guest("secret_denied", field)
        })
    }

    /// Adds what the run said to its events, in order, and answers each.
    async fn push_deltas(&self, of: Of, events: Vec<String>) -> Answer {
        self.answered(move |tx| {
            let live = of.live(tx, false)?;
            let (root, holder) = (live.run.root, of.run.to_string());
            let mut replies = Vec::with_capacity(events.len());
            for event in events {
                let read = (event.len() <= MAX_EVENT_BYTES).then(|| json::read(event.as_bytes()));
                let (kind, message) = match read {
                    None => ("request_too_large", "The event is too large."),
                    Some(Err(_)) => ("dispatch_error", "The event is not JSON."),
                    // What a run says is of what its whole tree may say.
                    Some(Ok(_)) if !rows::spend(&live.rows, root, Kind::Emits, &holder, 1)? => {
                        ("resource_limit", "The run has said all it may.")
                    }
                    Some(Ok(event)) => {
                        rows::tell(&live.rows, of.run, &rows::Told::Said(event))?;
                        replies.push(json::write(&object([("ok", Value::Bool(true))])));
                        continue;
                    }
                };
                let refusal = object([("type", kind.into()), ("message", message.into())]);
                replies.push(json::write(&object([("error", refusal)])));
            }
            live.home.signal(RUN_EVENTS);
            let replies = replies.iter().map(|reply| reply.as_str().into());
            Ok(Answer::Ok(Value::List(replies.collect())))
        })
        .await
    }

    /// Ends the run as its attempt closed. The same close posted again,
    /// when its answer was lost on the way, is answered as it was.
    async fn close(
        &self,
        of: Of,
        posted: Digest,
        end: End,
        uncertain: Vec<prima::locus::host_api::Uncertain>,
    ) -> Answer {
        self.answered(move |tx| {
            if let Some(answer) = of.closed_as(tx, posted, &end)? {
                return Ok(answer);
            }
            let live = of.live(tx, false)?;
            let most = live.runnable(&of)?.limits.max_response_size;
            let ended = match &end {
                End::Completed { output } if json::write(output).len() as u64 > most => {
                    RunEnd::Failed(TOO_LARGE)
                }
                End::Completed { output } => RunEnd::Completed(output.clone()),
                // It was stopped, and what it did by then is not known.
                End::Failed {
                    abandoned: true, ..
                } => RunEnd::Uncertain,
                End::Failed { .. } => RunEnd::Failed(GUEST_FAILED),
                End::Refused { .. } => RunEnd::Failed(GUEST_REFUSED),
            };
            let too_large = ended == RunEnd::Failed(TOO_LARGE);
            // What its runner could not vouch for stays beside what it
            // returned, with what the home could not vouch for itself.
            for post in uncertain {
                let post = UncertainPost {
                    op: post.op,
                    key: post.key,
                };
                rows::posted(&live.rows, of.run, &post, Known::Unknown)?;
            }
            let how = Ending {
                closed: match &end {
                    End::Completed { .. } => Closed::Complete,
                    End::Failed { .. } | End::Refused { .. } => Closed::Fail,
                },
                kill: false,
            };
            settle(&live.rows, of.run, &ended, how)?;
            rows::close(&live.home, of.run, posted, too_large)?;
            Ok(closed_answer(&end, too_large))
        })
        .await
    }

    /// What a worker service reports of its runners.
    pub(crate) async fn host_report(
        &self,
        callback: Callback,
        args: &Members,
    ) -> Result<(), &'static str> {
        if callback != Callback::RunnerExited {
            // What its runners did is the operator's to read, and nobody
            // here keeps it.
            return Ok(());
        }
        let exited = read_runner_exited(args).ok_or("malformed")?;
        let (store, sanctum) = (self.sanctum.store().clone(), self.sanctum.clone());
        let ended = self.write(move |tx| {
            // The opening it reports to is the one that answers, as this
            // transaction finds it.
            if exited.member != store.activation().to_string() {
                return Ok(Err("member_mismatch"));
            }
            let (home, rows) = (store.home(), tx.home::<OpusTables>());
            let attempts = exited.attempts.iter();
            for (run, fence) in attempts.filter_map(|attempt| read_attempt_id(home, attempt)) {
                // The runner that held it, or any while none had claimed it.
                let its = rows::live(&rows, run)?.is_some_and(|live| {
                    let runner = live.runner.as_ref();
                    live.generation.get() == fence
                        && runner.is_none_or(|runner| *runner == exited.runner)
                });
                if its {
                    let end = RunEnd::Failed(RUNNER_EXITED);
                    settle_anywhere(&sanctum, tx, run, &end, Ending::GONE)?;
                }
            }
            Ok(Ok(()))
        });
        ended.await.map_err(|_| "unavailable")?
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_reagent_is_run_only_if_its_bytes_fit_the_answer_that_carries_them() {
        // The larger of the two shipped.
        assert!(deliverable(775_824));
        // Sealed base64 of base64: nine bytes carried for every sixteen.
        let most = (0..MAX_ANSWER_BYTES)
            .rev()
            .find(|bytes| deliverable(*bytes));
        let most = most.unwrap();
        assert!((2_900_000..3_000_000).contains(&most), "{most}");
        assert!(!deliverable(most + 3));
        assert!(!deliverable(16 * 1024 * 1024));
    }

    fn response() -> sanctum::Attached {
        sanctum::Attached {
            status: 200,
            headers: Vec::new(),
            body: sanctum::Source::new(sanctum::testing::Listed(Default::default())),
        }
    }

    #[tokio::test(start_paused = true)]
    async fn a_request_the_teller_was_handed_and_never_answered_is_of_unknown_fate() {
        let within = Duration::from_secs(180);
        let began = tokio::time::Instant::now();
        // The teller has the request, and its head never comes.
        let stalled = std::future::pending::<Result<sanctum::Attached, Refusal>>;
        let (leaves, there) = Token::new();
        assert!(handed_over(stalled(), within, &there).await.is_none());
        assert_eq!(began.elapsed(), within);
        // Or whoever asked is gone first, and it is waited for no longer.
        let (began, later) = (tokio::time::Instant::now(), Duration::from_secs(7));
        let gone = async {
            tokio::time::sleep(later).await;
            leaves.cancel();
        };
        let (nothing, ()) = tokio::join!(handed_over(stalled(), within, &there), gone);
        assert!(nothing.is_none());
        assert_eq!(began.elapsed(), later);
        let (_leaves, there) = Token::new();

        // It says itself that it cannot tell.
        let unsure = Refusal::new(Class::Uncertain, Reason::new("send_uncertain"), "Perhaps.");
        assert!(
            handed_over(async { Err(unsure) }, within, &there)
                .await
                .is_none()
        );
        // What it did not send is said to be not sent, where it ran out of
        // time before it could too, and what it answered is its answer.
        for (class, reason) in [
            (Class::Unavailable, "connect_failed"),
            (Class::Timeout, "send_timeout"),
        ] {
            let refused = Refusal::new(class, Reason::new(reason), "No.");
            let not_sent = handed_over(async { Err(refused) }, within, &there).await;
            assert!(matches!(
                not_sent,
                Some(Err(NotSent {
                    kind: "request_failed",
                    ..
                }))
            ));
        }
        let answered = handed_over(async { Ok(response()) }, within, &there).await;
        assert!(matches!(
            answered,
            Some(Ok(sanctum::Attached { status: 200, .. }))
        ));
    }

    #[test]
    fn a_request_is_pinned_to_an_ipv4_address_it_may_reach_before_any_other() {
        let address = |text: &str| text.parse::<IpAddr>().unwrap();
        let (four, six) = (address("93.184.215.14"), address("2606:4700::1111"));
        let refused = Verdict::Refused(Blocked::Loopback);
        assert_eq!(chosen(&[]), None);
        assert_eq!(chosen(&[(address("127.0.0.1"), refused)]), None);
        assert_eq!(
            chosen(&[(six, Verdict::Public), (four, Verdict::Public)]),
            Some(four)
        );
        assert_eq!(
            chosen(&[(four, Verdict::Private), (six, Verdict::Public)]),
            Some(four)
        );
        assert_eq!(chosen(&[(six, Verdict::Public)]), Some(six));
        assert_eq!(
            chosen(&[(four, refused), (six, Verdict::Public)]),
            Some(six)
        );
    }
}
