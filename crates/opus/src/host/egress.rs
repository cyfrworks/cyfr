// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Where a run sends requests: the address each is pinned to, and the ones
//! the home sends for it with a credential attached.

use std::net::{IpAddr, SocketAddr};
use std::time::Duration;

use arca::WriteTx;
use compendium::{Moved, Need, Runnable};
use prima::dest::{Destination, HostPattern, Method, Scheme, Target};
use prima::digest::Digest;
use prima::json::Value;
use prima::locus::authority::Egress;
use prima::locus::host_api::{
    AttachedRequest, Callback, Pin, PinPurpose, PinRequest, read_attached_fetch, read_egress_pin,
    read_take_rate,
};
use prima::net::{self, Blocked, Verdict};
use prima::placement::{Place, Placement};
use prima::task::{BoxFuture, Token};
use prima::teller::{RequestHead, SendLimits};
use prima::{Class, Reason, Refusal, b64};
use sanctum::Attach;
use sanctum::cards::{Allowed, Fact, FactKind, LineKind, To};
use tokio::time::Instant;

use super::shown::Stopped;
use super::{
    CALL_WITHIN, Guarded, LOST, Live, Of, Step, answered, by_number, decide, denied, once,
    provider, standing_answer, unplaced, unread,
};
use crate::core::egress::chosen;
use crate::core::{self, Asked, Standing, Url};
use crate::locus::host::{Answer, Call, NotSent};
use crate::locus::{now_ms, random};
use crate::places::Use;
use crate::rows::Known;
use crate::runs::UncertainPost;
use crate::{Opus, rows};

/// How long a pin is good for.
const PIN_MS: u64 = 30_000;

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
        // It was answered, and that is all that is known of it.
        Ok(Err(why)) if why == sanctum::ANSWER_UNMASKABLE => Some(Err(NotSent {
            kind: "http_error",
            message: why.message.into_owned(),
        })),
        // Any other class is of a request that surely did not go out, that
        // of one the teller ran out of time for too.
        Ok(Err(why)) if why.class == Class::Uncertain => None,
        Ok(Err(why)) => Some(Err(NotSent {
            kind: "request_failed",
            message: why.message.into_owned(),
        })),
    }
}

/// What an attached request is admitted with.
struct Admitted {
    allowed: Allowed,
    limits: prima::locus::authority::Limits,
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

/// Has the `run` say that it was refused a request for where that would go,
/// and counts the request as one of its rate, which nothing sent counts.
fn astray(live: &Live<'_, '_>, run: &Of, runnable: &Runnable) -> Result<(), Refusal> {
    denied(live, "private_ip_blocked")?;
    let bucket = format!("http:{}", runnable.entry);
    rows::take(&live.rows, run.run, &bucket, &runnable.limits, now_ms())?;
    Ok(())
}

/// What code is told whose credential goes nowhere, by the name `why` of what
/// refuses its host.
fn not_sent_to(why: &str) -> Answer {
    let kind = match why {
        "resolution" => "dns_error",
        _ => "private_ip_blocked",
    };
    Answer::guest(kind, "CYFR doesn't send anything to that address.")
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

/// By which methods a run may send at all, as its manifest says it.
fn methods_of(egress: &Egress) -> Vec<Method> {
    let methods = egress.methods.iter();
    methods.filter_map(|name| method_of(name)).collect()
}

/// The same of schemes.
fn schemes_of(egress: &Egress) -> Vec<Scheme> {
    let known = [Scheme::Https, Scheme::Http].into_iter();
    let names = |it: &Scheme| egress.schemes.iter().any(|name| name == it.word());
    known.filter(names).collect()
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

/// Why a guest's request is refused that says itself what its connection's
/// credential is placed in, if it does.
fn fills_it_itself(placement: &Placement, headers: &[String], url: &Url) -> Option<Answer> {
    if !placement.is_filled(headers.iter().map(String::as_str), url.query()) {
        return None;
    }
    let (kind, what, name) = match placement.place() {
        Place::Header { name, .. } => ("credential_header_refused", "header", name),
        Place::Query { name, .. } => ("invalid_request", "parameter", name),
        // No manifest has one there.
        Place::Path { .. } => return None,
    };
    let message = format!("Its connection already sets the {what} {name}, so the request can't.");
    Some(Answer::guest(kind, &message))
}

/// What a guest is told of the request `call_id` that its person allowed and
/// whose credential could not be used all the same. Their yes is used up by
/// then, so it failed, as one that the teller did not send.
fn unsent(call_id: &str, why: Refusal) -> Answer {
    let kind = match why.class {
        Class::SetupRequired | Class::NotFound => "setup_required",
        _ => "request_failed",
    };
    Answer::Frames {
        call_id: call_id.to_owned(),
        sent: Err(NotSent {
            kind,
            message: why.message.into_owned(),
        }),
        until: Instant::now(),
    }
}

/// A fact of a card, as the home itself knows it or as its guest wrote it.
pub(super) fn fact(label: &str, value: &str, untrusted: bool) -> Fact {
    Fact {
        label: label.to_owned(),
        value: value.to_owned(),
        untrusted,
        kind: FactKind::Plain,
    }
}

/// Where `url` goes, as the card of a request says it: its host, with what is
/// asked there over and at which port where that is not the usual one.
fn address(url: &Url) -> Fact {
    let is_usual = url.scheme == "https" && url.port == 443;
    let said = if is_usual {
        url.host.clone()
    } else {
        url.origin()
    };
    fact("Address", &said, true)
}

/// Which of its credentials a reagent asks for, as a card says it: by the name its
/// manifest has for `need`. One that asks for no other says nothing by it.
pub(super) fn asked_for(needs: &[Need], need: &Need) -> Option<Fact> {
    let said = need.name.replace('_', " ");
    (needs.len() > 1).then(|| fact("Credential it asks for", &said, false))
}

/// Which page of its host `url` is, as the card of a request says it: the path,
/// whole, and that something stands behind its `?`, never what. Of one that
/// `holds` a credential of the run's that is said in its place. A path can hold
/// what must not be written down for good, and stands there while the card waits.
fn page(url: &Url, holds: bool) -> Vec<Fact> {
    let label = match url.query() {
        None | Some("") => "Path",
        Some(_) => "Path (the part after ? is not shown)",
    };
    if holds {
        return vec![Fact::hidden(label, "Not shown: it holds a credential.")];
    }
    let path = Fact::whole(label, url.path());
    path.into_iter().map(Fact::passing).collect()
}

/// Where an account's provider is dialed as its tokens are renewed: where a
/// run's own request to it would be.
struct Dialed<'a>(&'a Opus);

impl sanctum::Addresses for Dialed<'_> {
    fn pin<'a>(&'a self, host: &'a str, port: u16) -> BoxFuture<'a, Result<SocketAddr, Refusal>> {
        const NOWHERE: Refusal = Refusal::new(
            Class::Unavailable,
            Reason::new("provider_unreached"),
            "The account's provider couldn't be reached.",
        );
        Box::pin(async move {
            let judged = self.0.judged(host).await;
            let address = chosen(&judged).ok_or(NOWHERE)?;
            Ok(SocketAddr::new(address, port))
        })
    }
}

impl Opus {
    /// Answers a call that reaches out, or is counted as one that does.
    pub(super) async fn sends(&self, of: Of, call: Call) -> Answer {
        let args = &call.args;
        match call.callback {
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
            _ => match read_attached_fetch(args) {
                Some(request) => self.attached_fetch(of, request, &call.gone).await,
                None => unread(),
            },
        }
    }

    /// `allowed` with an account's token good for a while, where it is of an
    /// account: whatever uses a credential takes its permission through here
    /// first.
    pub(crate) async fn renewed(&self, allowed: Allowed) -> Result<Allowed, Refusal> {
        self.sanctum.vault().renewed(allowed, &Dialed(self)).await
    }

    /// The same for a request that is over `within` a time
    /// (`Vault::renewed_for`).
    pub(crate) async fn renewed_for(
        &self,
        allowed: Allowed,
        within: Duration,
    ) -> Result<Allowed, Refusal> {
        let vault = self.sanctum.vault();
        vault
            .renewed_for(allowed, Some(within), &Dialed(self))
            .await
    }

    /// One use of a bucket of the run's rate.
    fn take_rate(tx: &WriteTx<'_>, of: &Of, bucket: &str) -> Step<Answer> {
        let live = of.live(tx, false)?;
        let limits = live.runnable(of)?.limits;
        Ok(
            if rows::take(&live.rows, of.run, bucket, &limits, now_ms())? {
                Answer::Ok(Value::Bool(true))
            } else {
                Answer::guest(
                    "rate_limited",
                    &format!("Too many requests for {bucket}. Wait before the next one."),
                )
            },
        )
    }

    /// The addresses `host` is at, or the one it is itself, each as the one
    /// rule judges it.
    async fn judged(&self, host: &str) -> Vec<(IpAddr, Verdict)> {
        let addresses = match self.egress.known(host) {
            Some(addresses) => addresses,
            None => self.names.lookup(host).await,
        };
        self.egress.judge(host, addresses)
    }

    /// Why no request goes to `url`, where that is known before its host is
    /// looked up: nobody is asked about one that is refused all the same.
    fn is_refused(&self, url: &Url) -> Option<&'static str> {
        let addresses = self.egress.known(url.name())?;
        let judged = self.egress.judge(url.name(), addresses);
        chosen(&judged).is_none().then(|| blocked(&judged))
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
        let (at, asked, refused) = (of.clone(), url.clone(), self.is_refused(&url));
        let written = core::authority(&request.url).to_owned();
        // `holds` says that the page holds a credential.
        let decided_with = |holds: bool| {
            let (at, from, asked) = (at.clone(), from.clone(), asked.clone());
            let written = written.clone();
            self.guarded(&of, move |tx, looked| {
                let live = at.live(tx, false)?;
                let runnable = live.runnable(&at)?;
                let from = match &from {
                    None => None,
                    Some(from) => match rows::pinned(&live.rows, at.run, from)? {
                        Some(first) => Some(first),
                        // It was answered with no request of this run's.
                        None => return answered(Answer::refused("malformed")),
                    },
                };
                if let Err(why) = core::egress::reaches(&runnable.egress, &asked, from.as_ref()) {
                    if from.is_none() {
                        denied(&live, "domain_blocked")?;
                    }
                    return answered(Answer::refused(why));
                }
                if let Some(why) = refused {
                    astray(&live, &at, &runnable)?;
                    return answered(Answer::refused(why));
                }
                let mut facts = vec![address(&asked)];
                facts.extend(page(&asked, holds));
                let mut written = vec![written.clone()];
                written.extend((!holds).then(|| asked.path().to_owned()));
                let guarded = Guarded {
                    ask_no,
                    digest,
                    kind: LineKind::Http {
                        host: asked.name().to_owned(),
                        schemes: schemes_of(&runnable.egress),
                        methods: methods_of(&runnable.egress),
                    },
                    facts,
                    written,
                    stands: None,
                    moved: None,
                };
                decide(tx, &at, &live, &runnable, looked, guarded)
            })
        };
        // A run may send what it was shown to a host its person lets it reach,
        // and no card shows it.
        let mut decided = decided_with(false).await;
        if matches!(decided, Err(Stopped::Tells)) {
            decided = decided_with(true).await;
        }
        let held = match decided {
            // The permission of a request that carries nothing is used here.
            Ok((_, held)) => held,
            Err(stopped) => return stopped.answer(ask_no),
        };
        // A retry after a lost answer is answered the pin it was given.
        if let Some(pin) = held.filter(|pin| pin.expires_at > now_ms()) {
            return Answer::Ok(pin.to_json());
        }
        let judged = self.judged(url.name()).await;
        let Some(address) = chosen(&judged) else {
            let why = blocked(&judged);
            return self
                .answered(move |tx| {
                    let live = of.live(tx, false)?;
                    if !judged.is_empty() {
                        astray(&live, &of, &live.runnable(&of)?)?;
                    }
                    Ok(Answer::refused(why))
                })
                .await;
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
            // No pin was allowed for it, or the one that was has run out:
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

    /// A request whose credential the home attaches: decided, and then sent
    /// by the teller with the key where that is bound to go, which is the
    /// place its manifest names. Nothing is looked up before its person has
    /// allowed it, and nothing is sent for a runner that is `gone`.
    async fn attached_fetch(&self, of: Of, mut request: AttachedRequest, gone: &Token) -> Answer {
        let call_id = request.call_id.clone();
        let named = |answer: Answer| answer.with("call_id", call_id.as_str().into());
        for (name, _) in &request.headers {
            if net::is_credential(name) {
                let message = "A request that names a connection carries no credential header.";
                return named(Answer::guest("credential_header_refused", message));
            }
            if net::is_framing_or_override(name) {
                let message = format!("A request can't set the header {name}.");
                return named(Answer::guest("invalid_request", &message));
            }
        }
        // The teller refuses one that asks for a part. This one is asked
        // whole.
        let headers = &mut request.headers;
        headers.retain(|(name, _)| !net::asks_for_a_part(name));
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
        let (at, asked, refused_at) = (of.clone(), url.clone(), self.is_refused(&url));
        let (connection, verb) = (request.connection.clone(), request.method);
        let own: Vec<_> = request.headers.iter().map(|it| it.0.clone()).collect();
        let written = core::authority(&request.url).to_owned();
        let decided = self.guarded(&of, move |tx, looked| {
            let live = at.live(tx, false)?;
            let runnable = live.runnable(&at)?;
            let need = runnable.needs.iter().find(|need| need.name == connection);
            let attached = need.and_then(|need| Some((need.attach.clone()?, need)));
            let Some((placement, need)) = attached else {
                let message = "No credential is declared under that name.";
                return answered(Answer::guest("connection_not_granted", message));
            };
            if let Some(refused) = fills_it_itself(&placement, &own, &asked) {
                return answered(refused);
            }
            let by_it = |it: &&Moved| it.host == asked.name() && it.needs.contains(&need.name);
            let moved = runnable.moved.iter().find(by_it);
            // Where the key may go is what its manifest names and nothing
            // more.
            let hosts = need.hosts.iter();
            let destination = Destination {
                hosts: hosts
                    .filter_map(|host| HostPattern::parse(host).ok())
                    .collect(),
                scheme: Scheme::Https,
                port: 443,
                methods: methods_of(&runnable.egress),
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
                denied(&live, "domain_blocked")?;
                let message = "This credential isn't sent there.";
                return answered(Answer::guest("domain_blocked", message));
            }
            if let Some(why) = refused_at {
                astray(&live, &at, &runnable)?;
                return answered(not_sent_to(why));
            }
            let mut facts: Vec<_> = asked_for(&runnable.needs, need).into_iter().collect();
            // It is one of those that the credential may be sent to.
            facts.push(Fact::said("Address", asked.name()));
            // A page that holds a credential goes on no card, and this one is
            // refused for it: what is attached goes in its own place.
            facts.extend(page(&asked, false));
            facts.push(Fact::said("Request method", verb.word()));
            // In an address it is read by more than who it is sent to.
            facts.push(if placement.is_header() {
                Fact::aside("Sent as", placement.as_str())
            } else {
                Fact::said("Sent as", placement.as_str())
            });
            let guarded = Guarded {
                ask_no,
                digest,
                kind: LineKind::Credential {
                    need: provider(need).to_owned(),
                    destination,
                    placement: placement.clone(),
                    to: To {
                        method: verb,
                        host: asked.name().to_owned(),
                        path: asked.path().to_owned(),
                    },
                },
                facts,
                written: vec![written.clone()],
                stands: None,
                moved: moved.cloned(),
            };
            // The permission is used by the request it was given for, and the
            // request is one of the run's rate, which the keeper leaves to
            // the home to count.
            let allowed = once(tx, &at, &live, &runnable, looked, guarded)?;
            let bucket = format!("http:{}", runnable.entry);
            if !rows::take(&live.rows, at.run, &bucket, &runnable.limits, now_ms())? {
                let message = format!("Too many requests for {bucket}. Wait before the next one.");
                return answered(Answer::guest("rate_limited", &message));
            }
            Ok(Admitted {
                allowed,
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
            // Its place is there before anyone is asked: a permission is
            // given once, and is not used up by a home that is busy.
            let place = self.place_of(of.run, Use::Ask).await;
            let place = place.map_err(|why| {
                let busy = Answer::guest("rate_limited", &why.message);
                unplaced(&why, busy)
            })?;
            let Admitted { allowed, limits } =
                decided.await.map_err(|stopped| stopped.answer(ask_no))?;
            let timeout = prima::locus::authority::parse_duration(&limits.timeout);
            let timeout = timeout.and_then(|ms| u64::try_from(ms).ok());
            let timeout_ms = timeout.unwrap_or(30_000);
            // An account's token that is about to end is renewed first, which
            // sends nothing of the run's.
            let within = Duration::from_millis(timeout_ms);
            let renewed = self.renewed_for(allowed, within).await;
            let allowed = renewed.map_err(|why| unsent(&call_id, why))?;
            // Allowed, and only now looked up. The teller dials what the home
            // pins: a public address, or a private one of a host the operator
            // listed.
            let judged = self.judged(url.name()).await;
            let Some(address) = chosen(&judged) else {
                let (at, refused) = (of.clone(), not_sent_to(blocked(&judged)));
                let said = self.answered(move |tx| {
                    if !judged.is_empty() {
                        denied(&at.live(tx, false)?, "private_ip_blocked")?;
                    }
                    Ok(refused)
                });
                return Err(said.await);
            };
            let mut attach = Attach {
                line: digest,
                head: RequestHead {
                    method: request.method,
                    url: url.form(),
                    headers: request.headers,
                },
                address: SocketAddr::new(address, url.port),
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
            // it so. The credential is held to be there still, with all that
            // it was allowed for.
            let (at, post, unsent_as) = (of.clone(), post.clone(), call_id.clone());
            let still = self.step(move |tx| {
                let live = at.live(tx, false)?;
                let stands = at.sanctum.cards().stands(tx, allowed);
                let lasts = stands.and_then(|it| Ok((it.lasts(timeout_ms, tx.now())?, it)));
                let (timeout_ms, allowed) = match lasts {
                    Ok(lasts) => lasts,
                    Err(why) if matches!(why.class, Class::NotFound | Class::Stale) => {
                        return answered(unsent(&unsent_as, why));
                    }
                    Err(why) => return Err(why.into()),
                };
                rows::posted(&live.rows, at.run, &post, Known::Sent)?;
                Ok((timeout_ms, allowed))
            });
            let (timeout_ms, allowed) = still.await?;
            attach.limits.timeout_ms = timeout_ms;
            Ok((place, allowed, attach, timeout_ms))
        };
        let ready = tokio::time::timeout(CALL_WITHIN, ready).await;
        let (place, allowed, attach, timeout_ms) = match ready {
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
        let until = Instant::now() + within;
        let send = place.sends(allowed, attach);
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
}

#[cfg(test)]
mod tests {
    use super::*;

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
        let began = Instant::now();
        // The teller has the request, and its head never comes.
        let stalled = std::future::pending::<Result<sanctum::Attached, Refusal>>;
        let (leaves, there) = Token::new();
        assert!(handed_over(stalled(), within, &there).await.is_none());
        assert_eq!(began.elapsed(), within);
        // Or whoever asked is gone first, and it is waited for no longer.
        let (began, later) = (Instant::now(), Duration::from_secs(7));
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
