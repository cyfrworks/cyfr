// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What each host call of an open attempt is answered.
//!
//! A call is its attempt's only while the run has not ended, the attempt is
//! the one open, and its runner is the one that attached. What a manifest
//! does not declare is refused without asking anyone, and a guarded call
//! that no standing answer covers waits at a card of Sanctum's.

use std::net::{IpAddr, SocketAddr};
use std::time::Duration;

use arca::{Lane, WriteTx};
use prima::dest::{Destination, HostPattern, Method, Scheme, Target};
use prima::digest::Digest;
use prima::json::{self, Members, Value, object};
use prima::locus::host_api::{
    AttachedRequest, Callback, End, Pin, PinPurpose, PinRequest, read_attach, read_attached_fetch,
    read_egress_pin, read_fetch_artifact, read_outcome, read_push_deltas, read_record_denial,
    read_renew, read_runner_exited, read_take_rate,
};
use prima::locus::worker::{Assignment, TokenRefusal};
use prima::net::{self, Blocked, Reach, Verdict};
use prima::teller::{RequestHead, SendLimits};
use prima::{Actor, Class, Reason, Refusal, RunId, ScopeId, Seq, b64};
use sanctum::Attach;
use sanctum::cards::{Allowed, Checked, Fact, Line, LineKind};

use crate::Opus;
use crate::core::{self, Asked, Standing, Url};
use crate::locus::host::{Answer, Call, NotSent};
use crate::locus::{now_ms, random, read_attempt_id};
use crate::rows::{self, Claim, Run, WAKE};
use crate::runs::{LEASE_MS, RUN_ENDED, RUN_EVENTS, RUNNER_EXITED, RunEnd, RunEvent};
use crate::tables::OpusTables;

/// How long a pin is good for.
const PIN_MS: u64 = 30_000;
/// The longest one wait for a person's answer is held open.
const MAX_WAIT_MS: u64 = 20_000;
/// The most one event spans, and how many a run may say.
const MAX_EVENT_BYTES: usize = 64 * 1024;
const MAX_EVENTS: usize = 4_096;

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

/// The attempt a verified call is of.
#[derive(Clone)]
struct Of {
    scope: ScopeId,
    run: RunId,
    fence: u64,
    runner: String,
}

impl Of {
    /// `f` over the run, while the attempt is live and its runner's. One
    /// that only claims the attempt has not attached yet.
    fn live<T>(&self, claiming: bool, f: impl FnOnce(&mut Run) -> T) -> Result<T, &'static str> {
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
        rows::of(self.scope, self.run, held).unwrap_or(Err(LOST))
    }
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

    /// Answers one verified call of a runner.
    pub(crate) async fn host_call(&self, call: Call) -> Answer {
        let home = self.sanctum.store().home();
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
            scope,
            run,
            fence,
            runner: call.fields.runner.clone(),
        };
        let args = &call.args;
        let unread = || Answer::refused("malformed");
        match call.callback {
            Callback::Attach => match read_attach(args) {
                Some(token) => self.attach(&of, &call, &token),
                None => unread(),
            },
            Callback::Renew => match read_renew(args) {
                Some(attempts) => self.renew(&of, &call, &attempts),
                None => unread(),
            },
            Callback::FetchArtifact => match read_fetch_artifact(args) {
                Some(digest) => self.fetch_artifact(&of, digest),
                None => unread(),
            },
            Callback::TakeRate => match read_take_rate(args) {
                Some(bucket) => self.take_rate(&of, bucket),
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
                    self.close(of, outcome.end).await
                }
                _ => unread(),
            },
            Callback::RecordDenial => match read_record_denial(args) {
                Some(denial) => {
                    let event = object([("denied", denial.kind.as_str().into())]);
                    self.push_deltas(of, vec![json::write(&event)]).await;
                    Answer::Ok(Value::Bool(true))
                }
                None => unread(),
            },
            Callback::ReleaseChild => self.answer_live(&of, Answer::Ok(Value::Bool(true))),
            // Neither reagent this release runs declares storage, a secret
            // it may read, a question, a child or a tool, and what a
            // manifest does not declare is refused without asking.
            Callback::Storage => self.answer_live(
                &of,
                Answer::guest("storage_denied", "No storage is declared."),
            ),
            Callback::SecretGet => self.secret_get(&of, args),
            Callback::OauthToken => {
                self.answer_live(&of, Answer::guest("denied", "No provider is declared."))
            }
            Callback::AdmitChild | Callback::ToolCall => {
                self.answer_live(&of, Answer::guest("denied", "Nothing to call is declared."))
            }
            Callback::QuestionAsk => {
                let none = object([("none", "invalid".into())]);
                self.answer_live(&of, Answer::Ok(object([("answer", none)])))
            }
            // A worker service's reports come under its own key.
            Callback::RunnerExited | Callback::ReportEvents => unread(),
        }
    }

    /// `answer`, to an attempt that is live.
    fn answer_live(&self, of: &Of, answer: Answer) -> Answer {
        match of.live(false, |_| ()) {
            Ok(()) => answer,
            Err(why) => Answer::refused(why),
        }
    }

    /// The runner claims the attempt its assignment names.
    fn attach(&self, of: &Of, call: &Call, token: &prima::locus::worker::Token) -> Answer {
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
        let runner = of.runner.clone();
        let claimed = rows::of(of.scope, of.run, |run| {
            if run.ended() {
                return Err(ENDED);
            }
            if run.fence.get() != of.fence {
                return Err(LOST);
            }
            match &run.claim {
                Claim::Attached { runner: holder } if *holder != runner => Err("replayed"),
                Claim::Assigned | Claim::Attached { .. } => {
                    run.claim = Claim::Attached { runner };
                    Ok(())
                }
            }
        });
        match claimed.unwrap_or(Err(LOST)) {
            Ok(()) => Answer::Ok(object([])),
            Err(why) => Answer::refused(why),
        }
    }

    /// The attempts a runner still holds: its own until its lease's new
    /// end, and any other lost.
    fn renew(&self, of: &Of, call: &Call, attempts: &[String]) -> Answer {
        if let Err(why) = of.live(false, |_| ()) {
            return Answer::refused(why);
        }
        let lease = object([("lease_until", (now_ms() + LEASE_MS).into())]);
        let held = attempts.iter().map(|attempt| {
            let own = *attempt == call.fields.attempt.attempt;
            let answer = if own { lease.clone() } else { LOST.into() };
            (attempt.clone(), answer)
        });
        Answer::Ok(Value::Object(held.collect()))
    }

    /// The bytes of the reagent the run was admitted with.
    fn fetch_artifact(&self, of: &Of, digest: Digest) -> Answer {
        let bytes = of.live(false, |run| {
            (run.runnable.artifact.digest == digest).then(|| run.reagent.clone())
        });
        match bytes {
            Ok(Some(bytes)) => Answer::Ok(b64::encode(&bytes).as_str().into()),
            Ok(None) => Answer::refused("not_found"),
            Err(why) => Answer::refused(why),
        }
    }

    /// One use of a bucket of the run's rate, in the window its manifest
    /// names.
    fn take_rate(&self, of: &Of, bucket: String) -> Answer {
        let now = now_ms();
        let taken = of.live(false, |run| {
            let limits = &run.runnable.limits;
            let window = prima::locus::authority::parse_duration(&limits.rate_window);
            let window = window
                .and_then(|ms| u64::try_from(ms).ok())
                .unwrap_or(60_000);
            let most = limits.rate_requests;
            let (began, count) = run.rates.entry(bucket.clone()).or_insert((now, 0));
            if now.saturating_sub(*began) >= window {
                (*began, *count) = (now, 0);
            }
            *count += 1;
            *count <= most
        });
        match taken {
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
        let (standing, principal, manifest) = match of.live(false, read) {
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
        let written = of.live(false, |run| {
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
        let pinned = from.clone();
        let policy = of.live(false, |run| {
            let egress = &run.runnable.egress;
            let reached = egress.schemes.iter().any(|scheme| scheme == url.scheme)
                && net::domain_allowed(url.name(), &egress.domains);
            let came_from = pinned.map(|from| run.pins.get(&from).cloned());
            (reached, came_from)
        });
        match policy {
            Err(why) => return Answer::refused(why),
            Ok((false, _)) => return Answer::refused("domain"),
            Ok((true, Some(None))) => return Answer::refused("malformed"),
            // A hop elsewhere would carry the request's credentials there.
            Ok((true, Some(Some(first)))) if !first.same_origin(&url) => {
                return Answer::refused("redirect_credentials");
            }
            Ok((true, _)) => {}
        }
        let ask_no = request.ask_no;
        let bound = format!("{purpose}\n{}\n{}", from.unwrap_or_default(), url.form());
        let digest = Digest::of(bound.as_bytes());
        let kind = LineKind::Http {
            host: url.name().to_owned(),
        };
        let facts = vec![Fact {
            label: "Address".to_owned(),
            value: url.host.clone(),
            untrusted: true,
        }];
        let (sanctum, at) = (self.sanctum.clone(), of.clone());
        let decided =
            self.write(move |tx| Self::decide(&sanctum, tx, &at, ask_no, digest, kind, facts));
        let held = match decided.await {
            // The permission of a request that carries nothing is used here.
            Ok(Decided::Go(_, held)) => held,
            Ok(Decided::Answered(answer)) => return answer,
            Err(_) => return Answer::refused("unavailable"),
        };
        // The keeper asks again as it connects, and that spends the number.
        let pin = match held.filter(|_| !request.recheck) {
            Some(pin) => pin,
            None => {
                let judged = self.judged(&url).await;
                let allowed = |(_, verdict): &&(IpAddr, Verdict)| {
                    matches!(verdict, Verdict::Public | Verdict::Private)
                };
                let Some((address, _)) = judged.iter().find(allowed) else {
                    return Answer::refused(blocked(&judged));
                };
                let Ok(id) = random::<9>() else {
                    return Answer::refused("unavailable");
                };
                Pin {
                    id: format!("pin_{}", b64::encode_url(&id)),
                    ask_no,
                    scheme: url.scheme.to_owned(),
                    host: url.host.clone(),
                    address: SocketAddr::new(*address, url.port),
                    expires_at: now_ms() + PIN_MS,
                }
            }
        };
        let (kept, spends) = (pin.clone(), request.recheck);
        let written = of.live(false, move |run| {
            run.pins.insert(kept.id.clone(), url);
            if let Some(line) = run.lines.get_mut(&ask_no) {
                line.state = match spends {
                    true => Asked::Spent,
                    false => Asked::Allowed(Some(kept)),
                };
            }
        });
        match written {
            Ok(()) => Answer::Ok(pin.to_json()),
            Err(why) => Answer::refused(why),
        }
    }

    /// A request whose credential the home attaches: decided, and then
    /// sent by the teller with the key in the place its manifest names.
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
        let connection = request.connection.clone();
        let read = of.live(false, |run| {
            let runnable = &run.runnable;
            let need = runnable.needs.iter().find(|need| need.name == connection);
            let reached = runnable.egress.allows(url.scheme, url.name(), method);
            (
                need.cloned(),
                reached,
                runnable.egress.methods.clone(),
                runnable.limits.clone(),
            )
        });
        let (need, reached, methods, limits) = match read {
            Ok(read) => read,
            Err(why) => return named(Answer::refused(why)),
        };
        let attached = need.and_then(|need| Some((need.attach.clone()?, need)));
        let Some((placement, need)) = attached else {
            let message = "No credential is declared under that name.";
            return named(Answer::guest("connection_not_granted", message));
        };
        // Where the key may go is what its manifest names and nothing more.
        let hosts = need
            .hosts
            .iter()
            .filter_map(|host| HostPattern::parse(host).ok());
        let destination = Destination {
            hosts: hosts.collect(),
            scheme: Scheme::Https,
            port: 443,
            methods: methods.iter().filter_map(|name| method_of(name)).collect(),
            paths: Vec::new(),
        };
        let target = Target {
            scheme: Scheme::Https,
            host: url.name(),
            port: url.port,
            method: request.method,
            path: url.path(),
        };
        if !reached || url.scheme != "https" || !destination.covers(&target) {
            let message = "The credential is not sent there.";
            return named(Answer::guest("domain_blocked", message));
        }
        let judged = self.judged(&url).await;
        let public = |(_, verdict): &&(IpAddr, Verdict)| *verdict == Verdict::Public;
        let Some((address, _)) = judged.iter().find(public) else {
            let kind = match blocked(&judged) {
                "resolution" => "dns_error",
                _ => "private_ip_blocked",
            };
            return named(Answer::guest(
                kind,
                "That address is not one CYFR sends to.",
            ));
        };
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
            fact("Address", &url.host, true),
        ];
        let (sanctum, at) = (self.sanctum.clone(), of.clone());
        let decided = self.write(move |tx| {
            let decided = Self::decide(&sanctum, tx, &at, ask_no, digest, kind, facts)?;
            // The permission is used by the request it was given for, and
            // its number answers nothing more.
            if let Decided::Go(Some(_), _) = &decided {
                let spent = at.live(false, |run| {
                    run.holds_credential = true;
                    if let Some(line) = run.lines.get_mut(&ask_no) {
                        line.state = Asked::Spent;
                    }
                });
                if let Err(why) = spent {
                    return Ok(Decided::Answered(Answer::refused(why)));
                }
            }
            Ok(decided)
        });
        let allowed = match decided.await {
            Ok(Decided::Go(Some(allowed), _)) => allowed,
            // A permission is not kept from one call to the next.
            Ok(Decided::Go(None, _)) => return named(by_number("spent", ask_no)),
            Ok(Decided::Answered(answer)) => return named(answer),
            Err(_) => return named(Answer::refused("unavailable")),
        };
        let timeout = prima::locus::authority::parse_duration(&limits.timeout);
        let attach = Attach {
            head: RequestHead {
                method: request.method,
                url: url.form(),
                headers: request.headers,
            },
            address: SocketAddr::new(*address, url.port),
            placement,
            limits: SendLimits {
                request_bytes: limits.max_request_size,
                response_bytes: limits.max_response_size,
                timeout_ms: timeout
                    .and_then(|ms| u64::try_from(ms).ok())
                    .unwrap_or(30_000),
            },
            body: request.body,
        };
        let sent = self.sanctum.custody().send(allowed, attach).await;
        let sent = sent.map_err(|why| NotSent {
            kind: "request_failed",
            message: why.message.into_owned(),
        });
        Answer::Frames { call_id, sent }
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
            let settled = WAKE.notified();
            tokio::pin!(settled);
            // Whatever is settled from here on wakes this wait.
            settled.as_mut().enable();
            let state = of.live(false, |run| {
                run.lines.get(&ask_no).map(|line| line.state.clone())
            });
            let answer = match state {
                Err(why) => return Answer::refused(why),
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
            if tokio::time::timeout_at(until, settled).await.is_err() {
                return Answer::Ok(object([("pending", Value::Bool(true))]));
            }
        }
    }

    /// What a field's value is answered: none of this release's reagents
    /// may read one.
    fn secret_get(&self, of: &Of, args: &Members) -> Answer {
        let field = args
            .get("field")
            .and_then(Value::as_text)
            .unwrap_or_default();
        let attached = of.live(false, |run| {
            let needs = run.runnable.needs.iter();
            needs.into_iter().any(|need| need.attach.is_some())
        });
        match attached {
            Ok(true) => Answer::guest("disclosure_refused", field),
            Ok(false) => Answer::guest("secret_denied", field),
            Err(why) => Answer::refused(why),
        }
    }

    /// Adds what the run said to its events, in order, and answers each.
    async fn push_deltas(&self, of: Of, events: Vec<String>) -> Answer {
        let said = self.write(move |tx| {
            let replies = of.live(false, |run| {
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
            Ok(replies)
        });
        match said.await {
            Ok(Ok(replies)) => {
                let replies = replies.iter().map(|reply| reply.as_str().into());
                Answer::Ok(Value::List(replies.collect()))
            }
            Ok(Err(why)) => Answer::refused(why),
            Err(_) => Answer::refused("unavailable"),
        }
    }

    /// Ends the run as its attempt closed.
    async fn close(&self, of: Of, end: End) -> Answer {
        let closed = self.write(move |tx| {
            let closed = of.live(false, |run| {
                let most = run.runnable.limits.max_response_size;
                let (end, answer) = match end {
                    End::Completed { output } if json::write(&output).len() as u64 > most => {
                        let message = "the output exceeds the node's response size";
                        let failed = Answer::refused("failed").with("message", message.into());
                        (RunEnd::Failed(TOO_LARGE), failed)
                    }
                    End::Completed { output } => {
                        (RunEnd::Completed(output.clone()), Answer::Ok(output))
                    }
                    // It was stopped, and what it did by then is not known.
                    End::Failed {
                        error,
                        abandoned: true,
                    } => (RunEnd::Uncertain, Answer::Ok(error.as_str().into())),
                    End::Failed { error, .. } => (
                        RunEnd::Failed(GUEST_FAILED),
                        Answer::Ok(error.as_str().into()),
                    ),
                    End::Refused { error } => (
                        RunEnd::Failed(GUEST_REFUSED),
                        Answer::Ok(error.as_str().into()),
                    ),
                };
                run.end(end);
                answer
            });
            tx.home::<OpusTables>().signal(RUN_ENDED);
            Ok(closed)
        });
        match closed.await {
            Ok(Ok(answer)) => answer,
            Ok(Err(why)) => Answer::refused(why),
            Err(_) => Answer::refused("unavailable"),
        }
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
        let store = self.sanctum.store();
        if exited.member != store.activation().to_string() {
            return Err("member_mismatch");
        }
        let home = store.home();
        let ended = self.write(move |tx| {
            let attempts = exited.attempts.iter();
            for (run, fence) in attempts.filter_map(|attempt| read_attempt_id(home, attempt)) {
                rows::exited(run, fence, &exited.runner, RunEnd::Failed(RUNNER_EXITED));
            }
            tx.home::<OpusTables>().signal(RUN_ENDED);
            Ok(())
        });
        ended.await.map_err(|_| "unavailable")
    }
}
