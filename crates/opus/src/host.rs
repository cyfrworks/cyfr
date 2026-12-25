// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What each host call of an open attempt is answered.
//!
//! A call is its attempt's only while the run has not ended, the attempt is
//! the one open, and its runner is the one that attached. What a manifest
//! does not declare is refused without asking anyone, and a guarded call
//! that no standing answer covers waits at a card of Sanctum's.

use std::net::{IpAddr, SocketAddr};
use std::sync::Arc;
use std::time::Duration;

use arca::{Lane, ReadTx, Store, Tx, WriteTx};
use prima::dest::{Destination, HostPattern, Method, Scheme, Target};
use prima::digest::Digest;
use prima::json::{self, Members, Value, object};
use prima::locus::host_api::{
    AttachedRequest, Callback, End, MAX_ANSWER_BYTES, Pin, PinPurpose, PinRequest, read_attach,
    read_attached_fetch, read_egress_pin, read_fetch_artifact, read_outcome, read_push_deltas,
    read_record_denial, read_renew, read_runner_exited, read_take_rate,
};
use prima::locus::worker::{Assignment, TokenRefusal};
use prima::net::{self, Blocked, Reach, Verdict};
use prima::seal::sealed_len;
use prima::teller::{RequestHead, SendLimits};
use prima::{Actor, Class, Reason, Refusal, RunId, ScopeId, Seq, b64};
use sanctum::Attach;
use sanctum::cards::{Allowed, Checked, Fact, Line, LineKind};

use crate::Opus;
use crate::core::{self, Asked, Standing, Url};
use crate::locus::host::{Answer, Call, NotSent};
use crate::locus::{now_ms, random, read_attempt_id};
use crate::rows::{Claim, Closed, Run, Table};
use crate::runs::{
    LEASE_MS, RUN_ENDED, RUN_EVENTS, RUNNER_EXITED, RunEnd, RunEvent, UncertainPost,
};
use crate::tables::OpusTables;

/// How long a pin is good for.
const PIN_MS: u64 = 30_000;
/// The longest one wait for a person's answer is held open.
const MAX_WAIT_MS: u64 = 20_000;
/// The most one event spans, and how many a run may say.
const MAX_EVENT_BYTES: usize = 64 * 1024;
const MAX_EVENTS: usize = 4_096;

/// How long a call may take to be decided: what the keeper waits for its
/// answer (`host_api.json`'s `timeouts_ms`).
const CALL_WITHIN: Duration = Duration::from_secs(30);

/// What the teller answered a request it was handed, or none when nobody
/// can say whether the request was sent: the teller said so itself, or ran
/// out of time, or said nothing within `within`.
async fn handed_over(
    send: impl Future<Output = Result<sanctum::Attached, Refusal>>,
    within: Duration,
) -> Option<Result<sanctum::Attached, NotSent>> {
    match tokio::time::timeout(within, send).await {
        Ok(Ok(response)) => Some(Ok(response)),
        Err(_) => None,
        // The teller's own deadline spans the whole send: one it ran past may
        // have reached the other side first.
        Ok(Err(why)) if matches!(why.class, Class::Uncertain | Class::Timeout) => None,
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
const GUEST_REFUSED: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("call_refused"),
    "It could not be called that way.",
);

/// The attempt a verified call is of, in the opening that answers it.
#[derive(Clone)]
struct Of {
    table: Arc<Table>,
    store: Store,
    /// The opening and the generation the call's header named.
    member: String,
    generation: u64,
    scope: ScopeId,
    run: RunId,
    fence: u64,
    runner: String,
}

impl Of {
    /// `f` over the run, in a transaction of the opening the call named,
    /// while the attempt is live and its runner's. One that only claims the
    /// attempt has not attached yet.
    ///
    /// The transaction is the proof that this process still holds the home:
    /// a call that comes after it is lost reaches no row.
    fn live<'x, T>(
        &self,
        _tx: &impl Tx<'x>,
        claiming: bool,
        f: impl FnOnce(&mut Run) -> T,
    ) -> Result<T, &'static str> {
        let named = self.store.activation().to_string() == self.member
            && self.store.generation().get() == self.generation;
        if !named {
            return Err(LOST);
        }
        let held = |run: &mut Run| {
            if run.ended() {
                return Err(ENDED);
            }
            let attached = match &run.claim {
                Claim::Assigned => claiming,
                Claim::Attached { runner } => *runner == self.runner,
            };
            if run.fence.get() != self.fence || !attached {
                return Err(LOST);
            }
            Ok(f(run))
        };
        self.table
            .of(self.scope, self.run, held)
            .unwrap_or(Err(LOST))
    }
}

/// One use of `bucket` of the run's rate, in the window its manifest names.
/// False when the window's count is spent.
fn take(run: &mut Run, bucket: &str, now: u64) -> bool {
    let limits = &run.runnable.limits;
    let window = prima::locus::authority::parse_duration(&limits.rate_window);
    let window = window
        .and_then(|ms| u64::try_from(ms).ok())
        .unwrap_or(60_000);
    let most = limits.rate_requests;
    let (began, count) = run.rates.entry(bucket.to_owned()).or_insert((now, 0));
    if now.saturating_sub(*began) >= window {
        (*began, *count) = (now, 0);
    }
    *count += 1;
    *count <= most
}

/// The address a request is pinned to, among those `judged`: one that may
/// be reached, and an IPv4 one where there is one, since the island's guard
/// forwards nothing else from the role.
fn chosen(judged: &[(IpAddr, Verdict)]) -> Option<IpAddr> {
    let reached =
        |(_, verdict): &&(IpAddr, Verdict)| matches!(verdict, Verdict::Public | Verdict::Private);
    let mut reached = judged.iter().filter(reached).map(|(address, _)| *address);
    let first = reached.next()?;
    Some(if first.is_ipv4() {
        first
    } else {
        reached.find(IpAddr::is_ipv4).unwrap_or(first)
    })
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

/// What an attached request's decision came to.
enum Attaching {
    Go(Box<Admitted>),
    Answered(Answer),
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

/// What a line's decision came to.
enum Decided {
    Go(Option<Allowed>, Option<Pin>),
    Answered(Answer),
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

    /// One snapshot.
    async fn read<T: Send + 'static>(
        &self,
        f: impl FnOnce(&ReadTx<'_>) -> Result<T, Refusal> + Send + 'static,
    ) -> Result<T, Refusal> {
        self.sanctum.store().read(f).await
    }

    /// `f`'s answer, made in a transaction of the writer. Where none can be
    /// had, the call is answered as one the home could not take.
    async fn answered(&self, f: impl FnOnce(&WriteTx<'_>) -> Answer + Send + 'static) -> Answer {
        let answered = self.write(move |tx| Ok(f(tx))).await;
        answered.unwrap_or_else(|_| Answer::refused("unavailable"))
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
        if attempt.fence != fence || attempt.execution_id != crate::locus::execution_id(home, run) {
            return Answer::refused(LOST);
        }
        let of = Of {
            table: self.rows.clone(),
            store: store.clone(),
            member: call.fields.member.clone(),
            generation: attempt.generation,
            scope,
            run,
            fence,
            runner: call.fields.runner.clone(),
        };
        let args = &call.args;
        let unread = || Answer::refused("malformed");
        let live = |answer: Answer| {
            let at = of.clone();
            self.answered(move |tx| match at.live(tx, false, |_| ()) {
                Ok(()) => answer,
                Err(why) => Answer::refused(why),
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
                Some(digest) => {
                    self.answered(move |tx| Self::fetch_artifact(tx, &of, digest))
                        .await
                }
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
                Some(request) => self.attached_fetch(of, request).await,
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
            let runner = of.runner.clone();
            let lease_until = tx.now().0 + LEASE_MS;
            let claimed = of.live(tx, true, |run| match &run.claim {
                Claim::Attached { .. } => {}
                // From here it is its runner's, for as long as it renews.
                Claim::Assigned => {
                    run.claim = Claim::Attached { runner };
                    run.lease_until = lease_until;
                }
            });
            match claimed {
                Ok(()) => Answer::Ok(object([])),
                // Another runner holds the claim.
                Err(LOST) if of.claimed_by_another(tx) => Answer::refused("replayed"),
                Err(why) => Answer::refused(why),
            }
        })
        .await
    }

    /// The attempts a runner still holds: its own until its lease's new
    /// end, and any other lost.
    fn renew(tx: &WriteTx<'_>, of: &Of, own: &str, attempts: &[String]) -> Answer {
        // The attempt is its runner's for one lease more from now.
        let lease_until = tx.now().0 + LEASE_MS;
        if let Err(why) = of.live(tx, false, |run| run.lease_until = lease_until) {
            return Answer::refused(why);
        }
        let lease = object([("lease_until", (now_ms() + LEASE_MS).into())]);
        let held = attempts.iter().map(|attempt| {
            let answer = if attempt == own {
                lease.clone()
            } else {
                LOST.into()
            };
            (attempt.clone(), answer)
        });
        Answer::Ok(Value::Object(held.collect()))
    }

    /// The bytes of the reagent the run was admitted with.
    fn fetch_artifact(tx: &WriteTx<'_>, of: &Of, digest: Digest) -> Answer {
        let bytes = of.live(tx, false, |run| {
            (run.runnable.artifact.digest == digest).then(|| run.reagent.clone())
        });
        match bytes {
            Ok(Some(bytes)) => Answer::Ok(b64::encode(&bytes).as_str().into()),
            Ok(None) => Answer::refused("not_found"),
            Err(why) => Answer::refused(why),
        }
    }

    /// One use of a bucket of the run's rate.
    fn take_rate(tx: &WriteTx<'_>, of: &Of, bucket: &str) -> Answer {
        match of.live(tx, false, |run| take(run, bucket, now_ms())) {
            Ok(true) => Answer::Ok(Value::Bool(true)),
            Ok(false) => Answer::guest("rate_limited", &format!("The rate for {bucket} is spent.")),
            Err(why) => Answer::refused(why),
        }
    }

    /// Asks Sanctum about one guarded call, once, and writes down what its
    /// number has come to. A number that needs no decision is answered as
    /// it stands.
    fn decide(
        sanctum: &sanctum::Sanctum,
        tx: &WriteTx<'_>,
        of: &Of,
        ask_no: u64,
        digest: Digest,
        kind: LineKind,
        facts: Vec<Fact>,
    ) -> Result<Decided, Refusal> {
        let read = |run: &mut Run| {
            let standing = core::standing(run.lines.get(&ask_no), digest);
            (standing, run.person, run.runnable.manifest)
        };
        let (standing, principal, manifest) = match of.live(tx, false, read) {
            Ok(read) => read,
            Err(why) => return Ok(Decided::Answered(Answer::refused(why))),
        };
        if let Some(answer) = standing_answer(&standing, ask_no) {
            return Ok(Decided::Answered(answer));
        }
        if let Standing::Allowed(pin) = standing {
            return Ok(Decided::Go(None, pin));
        }
        let line = Line {
            by: Actor::Run {
                id: of.run,
                principal,
            },
            number: ask_no,
            manifest,
            digest,
            kind,
            facts,
        };
        let checked = sanctum.cards().check(tx, line)?;
        let (state, decided) = match checked {
            Checked::Allowed(allowed) => (Asked::Allowed(None), Decided::Go(Some(allowed), None)),
            Checked::Asked(card) => (
                Asked::Open(card),
                Decided::Answered(by_number("asked", ask_no)),
            ),
            Checked::Refused(_) => (
                Asked::Denied,
                Decided::Answered(by_number("line_denied", ask_no)),
            ),
        };
        let written = of.live(tx, false, |run| {
            run.lines.insert(ask_no, core::Line { digest, state });
            run.park();
        });
        tx.home::<OpusTables>().signal(RUN_EVENTS);
        Ok(match written {
            Ok(()) => decided,
            Err(why) => Decided::Answered(Answer::refused(why)),
        })
    }

    /// The addresses `url`'s host is at, each as the one rule judges it.
    async fn judged(&self, url: &Url) -> Vec<(IpAddr, Verdict)> {
        let Ok(endpoint) = self.locus.endpoint() else {
            return Vec::new();
        };
        let policy = &endpoint.egress;
        let listed = |host: &String| host.eq_ignore_ascii_case(url.name());
        let reach = Reach {
            own: &policy.own,
            private_host: policy.private_hosts.iter().any(listed),
        };
        let addresses = match url.literal() {
            Some(address) => vec![address],
            None => self.names.lookup(url.name()).await,
        };
        let judge = |address: IpAddr| (address, net::judge(address, reach));
        addresses.into_iter().map(judge).collect()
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
        let (sanctum, at, asked) = (self.sanctum.clone(), of.clone(), url.clone());
        let decided = self.write(move |tx| {
            let policy = at.live(tx, false, |run| {
                let egress = &run.runnable.egress;
                let reached = egress.schemes.iter().any(|scheme| scheme == asked.scheme)
                    && net::domain_allowed(asked.name(), &egress.domains);
                let came_from = from.map(|from| run.pins.get(&from).cloned());
                (reached, came_from)
            });
            let refused = |error| Ok(Decided::Answered(Answer::refused(error)));
            match policy {
                Err(why) => return refused(why),
                Ok((false, _)) => return refused("domain"),
                Ok((true, Some(None))) => return refused("malformed"),
                // A hop elsewhere would carry the request's credentials
                // there.
                Ok((true, Some(Some(first)))) if !first.same_origin(&asked) => {
                    return refused("redirect_credentials");
                }
                Ok((true, _)) => {}
            }
            let kind = LineKind::Http {
                host: asked.name().to_owned(),
            };
            let facts = vec![Fact {
                label: "Address".to_owned(),
                value: asked.host.clone(),
                untrusted: true,
            }];
            Self::decide(&sanctum, tx, &at, ask_no, digest, kind, facts)
        });
        let held = match decided.await {
            // The permission of a request that carries nothing is used here.
            Ok(Decided::Go(_, held)) => held,
            Ok(Decided::Answered(answer)) => return answer,
            Err(_) => return Answer::refused("unavailable"),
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
            let kept = of.live(tx, false, move |run| {
                let line = run.lines.get_mut(&ask_no)?;
                // The first address a number was pinned to is its pin: a
                // call that looked the host up beside it is answered that.
                let pin = match &line.state {
                    Asked::Allowed(Some(first)) if first.expires_at > now => first.clone(),
                    Asked::Allowed(_) => pin,
                    _ => return None,
                };
                line.state = Asked::Allowed(Some(pin.clone()));
                run.pins.insert(pin.id.clone(), url);
                Some(pin)
            });
            match kept {
                Ok(Some(pin)) => Answer::Ok(pin.to_json()),
                // Spent or settled otherwise while the host was looked up.
                Ok(None) => by_number("spent", ask_no),
                Err(why) => Answer::refused(why),
            }
        })
        .await
    }

    /// The keeper asks again about a pin as it connects. Nothing is looked
    /// up: in one transaction the number is found allowed and holding a pin
    /// for this very request, and is spent. It is answered that pin, once.
    async fn recheck_pin(&self, of: Of, ask_no: u64, digest: Digest) -> Answer {
        self.answered(move |tx| {
            let now = now_ms();
            let spent = of.live(tx, false, |run| {
                let standing = core::standing(run.lines.get(&ask_no), digest);
                let Standing::Allowed(Some(pin)) = standing else {
                    return Err(standing);
                };
                if pin.expires_at <= now {
                    return Err(Standing::Decide);
                }
                if let Some(line) = run.lines.get_mut(&ask_no) {
                    line.state = Asked::Spent;
                }
                Ok(pin)
            });
            match spent {
                Ok(Ok(pin)) => Answer::Ok(pin.to_json()),
                Ok(Err(standing)) => standing_answer(&standing, ask_no)
                    // No pin was approved for it, or the one that was has
                    // run out: there is nothing to connect to.
                    .unwrap_or_else(|| Answer::refused("denied")),
                Err(why) => Answer::refused(why),
            }
        })
        .await
    }

    /// A request whose credential the home attaches: decided, and then
    /// sent by the teller with the key in the place its manifest names.
    /// Nothing is looked up before its person has allowed it.
    async fn attached_fetch(&self, of: Of, request: AttachedRequest) -> Answer {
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
        let (sanctum, at, asked) = (self.sanctum.clone(), of.clone(), url.clone());
        let (connection, verb) = (request.connection.clone(), request.method);
        let decided = self.write(move |tx| {
            let read = at.live(tx, false, |run| {
                let runnable = &run.runnable;
                let need = runnable.needs.iter().find(|need| need.name == connection);
                let reached = runnable.egress.allows(asked.scheme, asked.name(), method);
                let (methods, limits) = (runnable.egress.methods.clone(), runnable.limits.clone());
                (
                    need.cloned(),
                    reached,
                    methods,
                    limits,
                    runnable.entry.to_string(),
                )
            });
            let answered = |answer| Ok(Attaching::Answered(answer));
            let (need, reached, methods, limits, entry) = match read {
                Ok(read) => read,
                Err(why) => return answered(Answer::refused(why)),
            };
            let attached = need.and_then(|need| Some((need.attach.clone()?, need)));
            let Some((placement, need)) = attached else {
                let message = "No credential is declared under that name.";
                return answered(Answer::guest("connection_not_granted", message));
            };
            // Where the key may go is what its manifest names and nothing
            // more.
            let hosts = need.hosts.iter();
            let destination = Destination {
                hosts: hosts
                    .filter_map(|host| HostPattern::parse(host).ok())
                    .collect(),
                scheme: Scheme::Https,
                port: 443,
                methods: methods.iter().filter_map(|name| method_of(name)).collect(),
                paths: Vec::new(),
            };
            let target = Target {
                scheme: Scheme::Https,
                host: asked.name(),
                port: asked.port,
                method: verb,
                path: asked.path(),
            };
            if !reached || asked.scheme != "https" || !destination.covers(&target) {
                let message = "The credential is not sent there.";
                return answered(Answer::guest("domain_blocked", message));
            }
            let kind = LineKind::Credential {
                need: need.name.clone(),
                destination,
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
            let allowed = match Self::decide(&sanctum, tx, &at, ask_no, digest, kind, facts)? {
                Decided::Go(Some(allowed), _) => allowed,
                // A permission is not kept from one call to the next.
                Decided::Go(None, _) => return answered(by_number("spent", ask_no)),
                Decided::Answered(answer) => return answered(answer),
            };
            // The permission is used by the request it was given for: its
            // number answers nothing more, and the request is one of the
            // run's rate, which the keeper leaves to the home to count.
            let bucket = format!("http:{entry}");
            let admitted = at.live(tx, false, |run| {
                if let Some(line) = run.lines.get_mut(&ask_no) {
                    line.state = Asked::Spent;
                }
                let within = take(run, &bucket, now_ms());
                run.holds_credential |= within;
                within
            });
            match admitted {
                Ok(true) => Ok(Attaching::Go(Box::new(Admitted {
                    allowed,
                    placement,
                    limits,
                }))),
                Ok(false) => {
                    let message = format!("The rate for {bucket} is spent.");
                    answered(Answer::guest("rate_limited", &message))
                }
                Err(why) => answered(Answer::refused(why)),
            }
        });
        // Everything before the teller is asked is bounded as any call is,
        // and a call given up here has sent nothing.
        let ready = async {
            let admitted = match decided.await {
                Ok(Attaching::Go(admitted)) => *admitted,
                Ok(Attaching::Answered(answer)) => return Err(answer),
                Err(_) => return Err(Answer::refused("unavailable")),
            };
            let Admitted {
                allowed,
                placement,
                limits,
            } = admitted;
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
                head: RequestHead {
                    method: request.method,
                    url: url.form(),
                    headers: request.headers,
                },
                address: SocketAddr::new(address, url.port),
                placement,
                limits: SendLimits {
                    request_bytes: limits.max_request_size,
                    response_bytes: limits.max_response_size,
                    timeout_ms,
                },
                body: request.body,
            };
            // The lookup took its time, and the run may have ended in it: the
            // credential is handed over only for an attempt that is still the
            // one open, as a transaction of the writer finds it now. That
            // transaction is the one that holds the home's lease.
            let at = of.clone();
            let still = self.write(move |tx| Ok(at.live(tx, false, |_| ())));
            match still.await {
                Ok(Ok(())) => {}
                Ok(Err(why)) => return Err(Answer::refused(why)),
                Err(_) => return Err(Answer::refused("unavailable")),
            }
            Ok((allowed, attach, timeout_ms))
        };
        let ready = tokio::time::timeout(CALL_WITHIN, ready).await;
        let (allowed, attach, timeout_ms) = match ready {
            Ok(Ok(ready)) => ready,
            Ok(Err(answer)) => return named(answer),
            Err(_) => return named(Answer::refused("unavailable")),
        };
        // From here the request may be on its way. It is waited for as long
        // as it may take, and its body is read no longer than that.
        let within = Duration::from_millis(timeout_ms);
        let until = tokio::time::Instant::now() + within;
        let send = self.sanctum.custody().send(allowed, attach);
        match handed_over(send, within).await {
            Some(sent) => Answer::Frames {
                call_id,
                sent,
                until,
            },
            // Nobody can say whether it was sent: the run keeps that, however
            // it ends, and the runner is told so, and never that it was not.
            None => {
                let post = UncertainPost {
                    op: "fetch".to_owned(),
                    key: call_id.clone(),
                };
                let (table, scope, run) = (of.table.clone(), of.scope, of.run);
                let kept = self.write(move |_tx| {
                    table.of(scope, run, |run| run.unsure(post));
                    Ok(())
                });
                match kept.await {
                    Ok(()) => named(Answer::refused(LOST)),
                    Err(_) => named(Answer::refused("unavailable")),
                }
            }
        }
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
        loop {
            let settled = of.table.wake.notified();
            tokio::pin!(settled);
            // Whatever is settled from here on wakes this wait.
            settled.as_mut().enable();
            let at = of.clone();
            let state = self.read(move |tx| {
                let line = |run: &mut Run| run.lines.get(&ask_no).map(|line| line.state.clone());
                Ok(at.live(tx, false, line))
            });
            let answer = match state.await {
                Err(_) => return Answer::refused("unavailable"),
                Ok(Err(why)) => return Answer::refused(why),
                Ok(Ok(None)) => return Answer::refused(LOST),
                Ok(Ok(Some(Asked::Open(_)))) => None,
                Ok(Ok(Some(Asked::Answered { allowed: false } | Asked::Denied))) => Some("denied"),
                Ok(Ok(Some(
                    Asked::Answered { allowed: true } | Asked::Allowed(_) | Asked::Spent,
                ))) => Some("allowed"),
            };
            if let Some(answer) = answer {
                return Answer::Ok(object([("answer", answer.into())]));
            }
            if tokio::time::timeout_at(until, settled).await.is_err() {
                return Answer::Ok(object([("pending", Value::Bool(true))]));
            }
        }
    }

    /// What a field's value is answered: none of this release's reagents
    /// may read one.
    fn secret_get(tx: &WriteTx<'_>, of: &Of, field: &str) -> Answer {
        let attached = of.live(tx, false, |run| {
            let mut needs = run.runnable.needs.iter();
            needs.any(|need| need.attach.is_some())
        });
        match attached {
            Ok(true) => Answer::guest("disclosure_refused", field),
            Ok(false) => Answer::guest("secret_denied", field),
            Err(why) => Answer::refused(why),
        }
    }

    /// Adds what the run said to its events, in order, and answers each.
    async fn push_deltas(&self, of: Of, events: Vec<String>) -> Answer {
        self.answered(move |tx| {
            let replies = of.live(tx, false, |run| {
                let reply = |event: String| {
                    let read =
                        (event.len() <= MAX_EVENT_BYTES).then(|| json::read(event.as_bytes()));
                    let (kind, message) = match read {
                        None => ("request_too_large", "The event is too large."),
                        Some(Err(_)) => ("dispatch_error", "The event is not JSON."),
                        Some(Ok(_)) if run.events.len() >= MAX_EVENTS => {
                            ("resource_limit", "The run has said all it may.")
                        }
                        Some(Ok(event)) => {
                            let seq = Seq(run.events.len() as u64 + 1);
                            run.events.push(RunEvent { seq, event });
                            return json::write(&object([("ok", Value::Bool(true))]));
                        }
                    };
                    let refusal = object([("type", kind.into()), ("message", message.into())]);
                    json::write(&object([("error", refusal)]))
                };
                events.into_iter().map(reply).collect::<Vec<_>>()
            });
            tx.home::<OpusTables>().signal(RUN_EVENTS);
            match replies {
                Ok(replies) => {
                    let replies = replies.iter().map(|reply| reply.as_str().into());
                    Answer::Ok(Value::List(replies.collect()))
                }
                Err(why) => Answer::refused(why),
            }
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
            if let Some(answer) = of.closed_as(tx, posted) {
                return answer;
            }
            let closed = of.live(tx, false, |run| {
                let most = run.runnable.limits.max_response_size;
                let (end, answer) = match end {
                    End::Completed { output } if json::write(&output).len() as u64 > most => {
                        let message = "the output exceeds the node's response size";
                        let fields = [("message".to_owned(), Value::from(message))];
                        (RunEnd::Failed(TOO_LARGE), Err(("failed", fields.into())))
                    }
                    End::Completed { output } => (RunEnd::Completed(output.clone()), Ok(output)),
                    // It was stopped, and what it did by then is not known.
                    End::Failed {
                        error,
                        abandoned: true,
                    } => (RunEnd::Uncertain, Ok(error.as_str().into())),
                    End::Failed { error, .. } => {
                        (RunEnd::Failed(GUEST_FAILED), Ok(error.as_str().into()))
                    }
                    End::Refused { error } => {
                        (RunEnd::Failed(GUEST_REFUSED), Ok(error.as_str().into()))
                    }
                };
                run.end(end);
                // What its runner could not vouch for stays beside what it
                // returned, with what the home could not vouch for itself.
                for post in uncertain {
                    run.unsure(UncertainPost {
                        op: post.op,
                        key: post.key,
                    });
                }
                run.closed = Some(Closed {
                    outcome: posted,
                    answer: answer.clone(),
                });
                answer
            });
            tx.home::<OpusTables>().signal(RUN_ENDED);
            match closed {
                Ok(answer) => recorded(answer),
                Err(why) => Answer::refused(why),
            }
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
        let store = self.sanctum.store().clone();
        let table = self.rows.clone();
        let ended = self.write(move |tx| {
            // The opening it reports to is the one that answers, as this
            // transaction finds it.
            if exited.member != store.activation().to_string() {
                return Ok(Err("member_mismatch"));
            }
            let home = store.home();
            let attempts = exited.attempts.iter();
            for (run, fence) in attempts.filter_map(|attempt| read_attempt_id(home, attempt)) {
                table.exited(run, fence, &exited.runner, RunEnd::Failed(RUNNER_EXITED));
            }
            tx.home::<OpusTables>().signal(RUN_ENDED);
            Ok(Ok(()))
        });
        ended.await.map_err(|_| "unavailable")?
    }
}

/// The answer a close was given.
fn recorded(answer: Result<Value, (&'static str, Members)>) -> Answer {
    match answer {
        Ok(value) => Answer::Ok(value),
        Err((error, fields)) => Answer::Refused { error, fields },
    }
}

impl Of {
    /// Whether the attempt is held by a runner that is not this call's.
    fn claimed_by_another<'x>(&self, _tx: &impl Tx<'x>) -> bool {
        let other = |run: &mut Run| match &run.claim {
            Claim::Attached { runner } => *runner != self.runner && run.fence.get() == self.fence,
            Claim::Assigned => false,
        };
        self.table.of(self.scope, self.run, other) == Some(true)
    }

    /// What this very close was answered when it was first posted, by the
    /// runner that closed the attempt. Any other close of an ended run is
    /// answered as one that ended.
    fn closed_as<'x>(&self, _tx: &impl Tx<'x>, posted: Digest) -> Option<Answer> {
        let same = |run: &mut Run| {
            let closed = run.closed.as_ref()?;
            let its_runner =
                matches!(&run.claim, Claim::Attached { runner } if *runner == self.runner);
            let same = closed.outcome == posted && run.fence.get() == self.fence && its_runner;
            same.then(|| closed.answer.clone())
        };
        let answer = self.table.of(self.scope, self.run, same)??;
        Some(recorded(answer))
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
        let stalled = std::future::pending::<Result<sanctum::Attached, Refusal>>();
        assert!(handed_over(stalled, within).await.is_none());
        assert_eq!(began.elapsed(), within);

        // It says itself that it cannot tell.
        let unsure = Refusal::new(Class::Uncertain, Reason::new("send_uncertain"), "Perhaps.");
        assert!(handed_over(async { Err(unsure) }, within).await.is_none());
        // Or that it ran out of time, with the request perhaps on its way.
        let late = Refusal::new(Class::Timeout, Reason::new("send_timeout"), "Too long.");
        assert!(handed_over(async { Err(late) }, within).await.is_none());
        // What it did not send is said to be not sent, and what it answered
        // is its answer.
        let refused = Refusal::new(Class::Unavailable, Reason::new("connect_failed"), "No.");
        let not_sent = handed_over(async { Err(refused) }, within).await;
        assert!(matches!(
            not_sent,
            Some(Err(NotSent {
                kind: "request_failed",
                ..
            }))
        ));
        let answered = handed_over(async { Ok(response()) }, within).await;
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
