// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What each route answers.
//!
//! A request is looked at in one order: which home and which page it is
//! for, then what it presents, and only then its body.

use std::convert::Infallible;
use std::sync::Arc;
use std::time::{Duration, Instant};

use hyper::body::{Bytes, Incoming};
use hyper::header::{
    ACCESS_CONTROL_ALLOW_ORIGIN, ALLOW, CACHE_CONTROL, CONNECTION, CONTENT_SECURITY_POLICY,
    CONTENT_TYPE, HeaderName, HeaderValue, REFERRER_POLICY, RETRY_AFTER, SEC_WEBSOCKET_ACCEPT,
    SET_COOKIE, STRICT_TRANSPORT_SECURITY, UPGRADE, X_CONTENT_TYPE_OPTIONS,
};
use hyper::{HeaderMap, Request, Response, StatusCode};
use opus::Received;
use prima::link::PeerKey;
use prima::op::IdempotencyKey;
use prima::{
    AdmissionEntry, CardId, Class, GateRejection, Ingress, OpName, Operation as _, OriginRule,
    Peer, Reason, Refusal, Stage,
};
use sanctum::ops::SessionEnd;
use sanctum::{Caller, Client, RawCall, Reach, Tracked};
use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;
use tokio::time::timeout;

use crate::asking::{Asking, Holder};
use crate::chat::Gateway;
use crate::io::{self, Arriving, Io, Taking, Unread, Whole};
use crate::link::Through;
use crate::places::{Held, Stranger};
use crate::routes::{self, Admission, Door, Found, Route, Verb};
use crate::site::{self, ANOTHER_HOST, ANOTHER_ORIGIN, Reached};
use crate::{AsyncConn, Home, auth, device, kernel, link, socket};

/// The most the body of a call, of a webhook's delivery and of what a chat
/// platform posts spans (`emissary.md` §4.11).
const MAX_CALL_BYTES: usize = 1024 * 1024;
/// How long a body may take to come.
pub(crate) const BODY_WITHIN: Duration = Duration::from_secs(30);
/// The same of a call that may only take authority away, where its caller has
/// all the ordinary places they may: it has one of the few beside those.
const TAKES_AWAY_WITHIN: Duration = Duration::from_secs(3);

pub(crate) type Answer = Response<Whole>;

pub(crate) const NO_ROUTE: Refusal =
    surface(Class::NotFound, "not_found", "There is nothing here.");
const IN_A_FRAME: Refusal = surface(
    Class::Forbidden,
    "not_in_a_frame",
    "This can't be opened inside another page.",
);
pub(crate) const NOT_JSON: Refusal = surface(
    Class::InvalidArgument,
    "body_unreadable",
    "That request couldn't be read.",
);
const KEY_UNREADABLE: Refusal = surface(
    Class::InvalidArgument,
    "idempotency_key_unreadable",
    "The request's ID isn't valid.",
);
const TOO_LARGE: Refusal = surface(
    Class::InvalidArgument,
    "body_too_large",
    "That request is too large.",
);
const TOO_SLOW: Refusal = surface(
    Class::Timeout,
    "body_too_slow",
    "That request took too long to arrive.",
);
const NOT_TEXT: Refusal = surface(
    Class::InvalidArgument,
    "body_not_text",
    "That request isn't text.",
);
const CLOSING: Refusal = surface(
    Class::Unavailable,
    "home_closing",
    "This CYFR is shutting down. Try again once it is back.",
);

pub(crate) const fn surface(class: Class, reason: &'static str, message: &'static str) -> Refusal {
    Refusal::new(class, Reason::new(reason), message).at(Stage::Surface)
}

const SEC_FETCH_DEST: HeaderName = HeaderName::from_static("sec-fetch-dest");
const OPENER_POLICY: HeaderName = HeaderName::from_static("cross-origin-opener-policy");
const LINK_CONNECTIONS: HeaderName = HeaderName::from_static(prima::link::CONNECTIONS_HEADER);
const IDEMPOTENCY_KEY: HeaderName = HeaderName::from_static("idempotency-key");
const CONFIRMATION: HeaderName = HeaderName::from_static("cyfr-confirmation");

pub(crate) const JSON: &str = "application/json";
const SCRIPT: &str = "text/javascript; charset=utf-8";
const PAGE: &str = "text/html; charset=utf-8";
const TEXT: &str = "text/plain; charset=utf-8";
/// Whatever is at a path that names what it hashes to is never anything
/// else there.
const FOR_GOOD: &str = "public, max-age=31536000, immutable";

/// What keeps a browser that came by TLS to it, at this home and below its
/// name, for two years.
const KEEPS_TO_TLS: &str = "max-age=63072000; includeSubDomains";

/// What the kernel document is held to (`emissary.md` §4.5).
const KERNEL_POLICY: &str = "default-src 'none'; script-src 'self'; style-src 'self'; \
    connect-src 'self'; frame-src 'self'; frame-ancestors 'none'; form-action 'none'; \
    base-uri 'none'; require-trusted-types-for 'script'";

/// What the application's files are held to. Below a sandbox `'self'` is
/// nowhere, so its own folder is spelled out. It may compile WebAssembly and
/// start a worker from a blob of its own, which this holds too: neither
/// connects anywhere.
fn app_policy(address: &str, hash: &str) -> String {
    let own = format!("{address}/_app/{hash}/");
    format!(
        "sandbox allow-scripts; default-src 'none'; script-src {own} 'wasm-unsafe-eval'; \
         style-src {own}; font-src {own}; img-src blob: data:; worker-src blob:; \
         connect-src 'none'; frame-src 'none'; form-action 'none'; base-uri 'none'"
    )
}

pub(crate) fn answer(
    status: StatusCode,
    content_type: &'static str,
    body: impl Into<Bytes>,
) -> Answer {
    let mut answer = Response::new(Whole::from(body.into()));
    *answer.status_mut() = status;
    let headers = answer.headers_mut();
    for (name, value) in [
        (CONTENT_TYPE, content_type),
        (X_CONTENT_TYPE_OPTIONS, "nosniff"),
        (REFERRER_POLICY, "no-referrer"),
    ] {
        headers.insert(name, HeaderValue::from_static(value));
    }
    answer
}

pub(crate) fn with(mut answer: Answer, name: HeaderName, value: &'static str) -> Answer {
    answer
        .headers_mut()
        .insert(name, HeaderValue::from_static(value));
    answer
}

/// The same answer under `policy`, which this home wrote.
fn under(mut answer: Answer, policy: &str) -> Answer {
    // One that is no header's text would leave a page under no policy.
    match HeaderValue::from_str(policy) {
        Ok(policy) => {
            answer.headers_mut().insert(CONTENT_SECURITY_POLICY, policy);
            answer
        }
        Err(_) => refused(&NO_ROUTE.into()),
    }
}

/// JSON that is somebody's own, and kept nowhere on its way.
pub(crate) fn json(status: StatusCode, body: String) -> Answer {
    with(answer(status, JSON, body), CACHE_CONTROL, "no-store")
}

pub(crate) fn said(value: &impl Serialize) -> Answer {
    match serde_json::to_string(value) {
        Ok(body) => json(StatusCode::OK, body),
        Err(_) => json(StatusCode::INTERNAL_SERVER_ERROR, "{}".to_owned()),
    }
}

/// Why something was not done, with the status its class has.
fn refused(why: &GateRejection) -> Answer {
    let status = StatusCode::from_u16(why.class().http_status());
    let status = status.unwrap_or(StatusCode::INTERNAL_SERVER_ERROR);
    json(status, serde_json::to_string(why).unwrap_or_default())
}

/// The whole of `request`'s body, which is of the media type `named`.
pub(crate) async fn body_of(
    request: Request<Arriving>,
    named: &str,
    (most, within): (usize, Duration),
) -> Result<Vec<u8>, Refusal> {
    // A form some other page posts can say any other type than this.
    let typed = site::only(request.headers(), &CONTENT_TYPE).ok().flatten();
    let typed = typed.and_then(|it| it.split(';').next()).map(str::trim);
    if !typed.is_some_and(|typed| typed.eq_ignore_ascii_case(named)) {
        return Err(NOT_JSON);
    }
    whole(request, (most, within)).await
}

/// The whole of `request`'s body, as JSON text.
pub(crate) async fn body(request: Request<Arriving>, most: usize) -> Result<Vec<u8>, Refusal> {
    body_of(request, JSON, (most, BODY_WITHIN)).await
}

/// The whole of `request`'s body, whatever it says it is.
async fn whole(
    request: Request<Arriving>,
    (most, within): (usize, Duration),
) -> Result<Vec<u8>, Refusal> {
    match timeout(within, io::read(request.into_body(), most)).await {
        Ok(Ok(body)) => Ok(body),
        Ok(Err(Unread::TooLarge)) => Err(TOO_LARGE),
        Ok(Err(Unread::Cut)) => Err(NOT_JSON),
        Err(_) => Err(TOO_SLOW),
    }
}

/// Whether a browser asks for this to show it in a frame.
fn is_framed(headers: &HeaderMap) -> bool {
    let mut destinations = headers.get_all(SEC_FETCH_DEST).iter();
    destinations.any(|it| matches!(it.as_bytes(), b"iframe" | b"frame"))
}

/// Where a request came from.
#[derive(Clone, Copy)]
pub(crate) struct Arrived {
    pub(crate) ingress: Ingress,
    /// Where whoever sent it is, for their tries to be counted by.
    pub(crate) client: Client,
    /// The installation it came through the link by.
    pub(crate) through: Option<Through>,
    /// The number of its connection, should it become a device's channel.
    nth: u64,
}

impl Arrived {
    pub(crate) fn peer(&self) -> Option<PeerKey> {
        self.through.map(|through| through.peer)
    }

    /// The place it has for as long as it has proven nothing. There are only
    /// so many, for one client and for all of them.
    fn stranger(&self, home: &Home) -> Result<Stranger, Refusal> {
        home.strangers.one(self.ingress, self.client)
    }

    /// Takes a socket this request becomes into account, for one that came
    /// through the link: it ends once its installation may hold it no more.
    fn tracked(&self, home: &Home) -> Result<Option<Tracked>, Refusal> {
        let link = home.sanctum.link();
        let tracked = self
            .through
            .map(|through| link.track(through.peer, through.reach));
        tracked.transpose()
    }
}

/// What a request was admitted as, for the home's counts.
fn admitted_as(found: &Found<'_>) -> &'static str {
    match found {
        Found::Route(route, _) => match route.admission {
            Admission::Entry(entry) => entry.name(),
            Admission::Door(Door::Call) => "call",
            Admission::Door(Door::Sync) => "sync",
        },
        Found::OtherVerb(_) | Found::None => "nothing",
    }
}

/// Whether it is the link service's own channel that is asked for.
fn is_control(found: &Found<'_>) -> bool {
    matches!(
        found,
        Found::Route(route, _) if route.admission == Admission::Entry(AdmissionEntry::LinkAdmit)
    )
}

/// Answers one request that came in by an ingress, from whoever is at the
/// other end of its connection.
pub(crate) async fn request<C: AsyncConn>(
    (home, chat): (&Arc<Home>, &Gateway),
    (ingress, peer): (Ingress, Peer),
    request: Request<Incoming>,
) -> Result<Answer, Infallible> {
    let began = Instant::now();
    // Before anything is waited for, and for every way in alike.
    let nth = home.sanctum.link().begins();
    let path = request.uri().path().to_owned();
    let found = routes::find(ingress, request.method(), &path);
    let admitted = admitted_as(&found);
    let control = is_control(&found);
    let reached = home.reached(ingress, control, request.uri(), request.headers());
    let reached = reached.await;
    // Said with whatever is answered, a refusal too. Of a name that is not
    // the home's it says nothing.
    let keeps_to_tls = reached.as_ref().is_ok_and(Reached::keeps_to_tls);
    let (request, left) = io::arriving(request);
    let answered = route::<C>(
        (home, chat),
        (ingress, peer, nth),
        (found, reached),
        request,
    )
    .await;
    let mut answered = answered.unwrap_or_else(|why| {
        let mut answer = refused(&why);
        // A place may be free at any moment. What is counted by the minute is
        // taken again in the next.
        if why.class() == Class::RateLimited && *why.refusal() != kernel::BUSY {
            let after = sanctum::retry_after_s(home.sanctum.store().now());
            let after = HeaderValue::from(after);
            answer.headers_mut().insert(RETRY_AFTER, after);
        }
        answer
    });
    if keeps_to_tls {
        answered = with(answered, STRICT_TRANSPORT_SECURITY, KEEPS_TO_TLS);
    }
    home.counts
        .count(admitted, answered.status(), began.elapsed());
    left.comes(|| home.strangers.lets_go(ingress)).await;
    Ok(answered)
}

async fn route<C: AsyncConn>(
    (home, chat): (&Arc<Home>, &Gateway),
    (ingress, peer, nth): (Ingress, Peer, u64),
    (found, reached): (Found<'_>, Result<Reached, Refusal>),
    request: Request<Arriving>,
) -> Result<Answer, GateRejection> {
    let headers = request.headers();
    let own_frames = matches!(
        found,
        Found::Route(route, _) if route.opens_in_a_frame()
    );
    // Before anything the request presents is looked at: a page of another
    // site that shows this one in a frame has the browser send its cookies.
    if is_framed(headers) && !own_frames {
        return Err(IN_A_FRAME.into());
    }
    let reached = match reached {
        Ok(reached) => reached,
        Err(why) if why == ANOTHER_HOST => {
            let mut elsewhere = refused(&ANOTHER_HOST.into());
            *elsewhere.status_mut() = StatusCode::MISDIRECTED_REQUEST;
            return Ok(elsewhere);
        }
        Err(why) => return Err(why.into()),
    };
    let is_control = is_control(&found);
    // Whatever the link service passed on is its peer's, and is held to how
    // far that reaches before it is said whether there is such a thing.
    let through = match ingress {
        Ingress::Tunnel if !is_control => Some(link::admits(home, &found, headers).await?),
        Ingress::Tunnel | Ingress::Loopback | Ingress::Proxy | Ingress::HomeSocket => None,
    };
    let (route, rest) = match found {
        Found::Route(route, rest) => (route, rest),
        Found::OtherVerb(verbs) => {
            let mut other = refused(&NO_ROUTE.into());
            *other.status_mut() = StatusCode::METHOD_NOT_ALLOWED;
            return Ok(with(other, ALLOW, verbs));
        }
        Found::None => return Err(NO_ROUTE.into()),
    };
    let arrived = Arrived {
        ingress,
        client: site::client(ingress, peer, headers),
        through,
        nth,
    };
    let entry = match route.admission {
        Admission::Entry(entry) => entry,
        Admission::Door(Door::Call) => {
            let asking = Asking::of(arrived, &reached, headers)?;
            let caller = asking.caller(&home.sanctum).await?;
            let name = rest.first().and_then(|name| OpName::parse(name));
            let name = name.ok_or(kernel::NOT_OFFERED)?;
            // Its body has yet to come, and its answer to be taken.
            let (place, takes_away) = match Holder::of(&caller) {
                None => {
                    let stranger: Held = Box::new(arrived.stranger(home)?);
                    (stranger, false)
                }
                Some(holder) => match home.holders.call(&holder) {
                    Some(place) => (place, false),
                    None if home.may_take_away(&name) => {
                        let beside = home.holders.takes_away(&holder);
                        (beside.ok_or(kernel::BUSY)?, true)
                    }
                    None => return Err(kernel::BUSY.into()),
                },
            };
            let answered = call(home, &asking, &caller, (name, takes_away), request).await?;
            return Ok(answered.map(|body| body.keeping(Some(place))));
        }
        Admission::Door(Door::Sync) => {
            let asking = Asking::of(arrived, &reached, headers)?;
            let (stranger, tracked) = (arrived.stranger(home)?, arrived.tracked(home)?);
            return upgraded::<C, _, _>(home, request, None, move |home, socket, early| {
                kernel::carry(home, socket, early, (asking, stranger), tracked)
            });
        }
    };
    let origin = held_to(route, &reached, headers)?;
    // Until its body has come, its answer is taken or its socket has said
    // whose it is.
    let stranger = match entry {
        // Each is answered by its head alone, which is where the link service
        // proves itself.
        AdmissionEntry::Health | AdmissionEntry::Telemetry | AdmissionEntry::LinkAdmit => None,
        // A page has a place for the files it is long in taking, and for none
        // it begins with: refused one of those, it could not say so.
        AdmissionEntry::ShellAssets => shell_stranger(home, arrived, &rest)?,
        AdmissionEntry::OAuthCallback if route.verb == Verb::Get => None,
        _ => Some(arrived.stranger(home)?),
    };
    let answered = match (entry, route.verb) {
        (AdmissionEntry::ShellAssets, _) => shell(home, &reached, request.uri().path(), &rest),
        // The page that posts what its address carried, the same for all.
        (AdmissionEntry::OAuthCallback, Verb::Get) => {
            shell(home, &reached, request.uri().path(), &[])
        }
        (AdmissionEntry::SignIn | AdmissionEntry::Setup | AdmissionEntry::Invite, _) => {
            let origin = origin.ok_or(ANOTHER_ORIGIN)?;
            auth::door(home, arrived, origin, entry, request).await
        }
        (AdmissionEntry::HomeProof, _) => {
            let asked = request.uri().query().unwrap_or_default();
            auth::whose(home, &reached.address(), arrived.peer(), asked).await
        }
        (AdmissionEntry::DeviceUnlock, _) => {
            let origin = origin.ok_or(ANOTHER_ORIGIN)?;
            auth::unlock(home, arrived, origin, request).await
        }
        (AdmissionEntry::OAuthCallback, Verb::Post) => {
            let asking = Asking::of(arrived, &reached, headers)?;
            auth::came_back(home, &asking, request).await
        }
        (AdmissionEntry::DeviceChannel, _) => {
            let at = device::At {
                origin: reached.address(),
                ingress,
                client: arrived.client,
                nth: arrived.nth,
                peer: arrived.peer(),
                tracked: arrived.tracked(home)?,
                joining: through.is_some_and(|it| !matches!(it.reach, Reach::Standing(_))),
                place: stranger.map(|stranger| Box::new(stranger) as Held),
            };
            return upgraded::<C, _, _>(home, request, None, move |home, socket, early| {
                device::carry(home, socket, early, at)
            });
        }
        (AdmissionEntry::LinkAdmit, _) => {
            let agreed = link::agreed(home, headers)?;
            let agreed = Some((agreed, prima::link::PROTOCOL));
            let mut opened = upgraded::<C, _, _>(home, request, agreed, link::carry)?;
            // The service passes on no more of its peers' than leaves a
            // place for this channel.
            let taken = HeaderValue::from(home.site.of_a_peer);
            opened.headers_mut().insert(LINK_CONNECTIONS, taken);
            Ok(opened)
        }
        (AdmissionEntry::WebhookSignature, _) => hook(home, arrived, &rest, request).await,
        (AdmissionEntry::ChatSignature, Verb::Get) => {
            let query = request.uri().query().unwrap_or_default();
            let challenge = chat.is_asked(arrived.client, &rest, query).await?;
            // The platform's own words, which no page is made of.
            let echoed = answer(StatusCode::OK, TEXT, challenge);
            Ok(with(echoed, CACHE_CONTROL, "no-store"))
        }
        (AdmissionEntry::ChatSignature, Verb::Post) => {
            home.sanctum.delivered_from(arrived.client)?;
            let given = chat.is_signed(&rest, headers)?;
            let body = whole(request, (MAX_CALL_BYTES, BODY_WITHIN)).await?;
            chat.is_posted(&rest, &given, body).await?;
            Ok(said(&Nothing {}))
        }
        (AdmissionEntry::Health, _) => Ok(health(home, route.path).await),
        (AdmissionEntry::Telemetry, _) => Ok(json(StatusCode::OK, home.counts.said(home))),
        // It has no route (`routes::tests`).
        (AdmissionEntry::ChannelPairing, _) => Err(NO_ROUTE.into()),
    };
    answered.map(|answer| answer.map(|body| body.keeping(stranger)))
}

/// Holds a request to what its route's entry says of where it was made
/// from, and answers the page it says, if it says one. What is given a
/// credential by a browser says the home's own page. What attaches its own
/// need say none, and one it says is the home's own. A page that is only
/// read is held to nothing: the same bytes are everyone's.
fn held_to(
    route: &Route,
    reached: &Reached,
    headers: &HeaderMap,
) -> Result<Option<String>, Refusal> {
    let Admission::Entry(entry) = route.admission else {
        return Ok(None);
    };
    match (entry.origin(), route.verb) {
        (Some(OriginRule::Browser), Verb::Post) => {
            let origin = reached.origin(headers)?.ok_or(ANOTHER_ORIGIN)?;
            Ok(Some(origin))
        }
        (Some(OriginRule::Machine), _) => reached.origin(headers),
        (Some(OriginRule::Browser), Verb::Get) | (None, _) => Ok(None),
    }
}

/// Whether the home answers, and whether it is ready for what is asked of
/// it: its rows read, and it takes what is new.
async fn health(home: &Home, path: &str) -> Answer {
    #[derive(Serialize)]
    struct Health {
        ok: bool,
    }
    let ready = async {
        let read = home.sanctum.store().read(|_| Ok::<_, Refusal>(()));
        !home.closing().is_cancelled() && read.await.is_ok()
    };
    let ok = path == "/api/health" || ready.await;
    let mut answer = said(&Health { ok });
    if !ok {
        *answer.status_mut() = StatusCode::SERVICE_UNAVAILABLE;
    }
    answer
}

/// A webhook's delivery: its body as it came, byte for byte, and every
/// header in the order they came. Whoever owns the webhook says whether it
/// is taken. Whoever posts more of them than one may is refused before any
/// is read, whichever webhook they name.
async fn hook(
    home: &Home,
    arrived: Arrived,
    rest: &[&str],
    request: Request<Arriving>,
) -> Result<Answer, GateRejection> {
    home.sanctum.delivered_from(arrived.client)?;
    let slug = rest.first().copied().unwrap_or_default().to_owned();
    let read = |(name, value): (&HeaderName, &HeaderValue)| {
        Some((name.as_str().to_owned(), value.to_str().ok()?.to_owned()))
    };
    let headers: Vec<_> = request.headers().iter().filter_map(read).collect();
    let body = whole(request, (MAX_CALL_BYTES, BODY_WITHIN)).await?;
    if std::str::from_utf8(&body).is_err() {
        return Err(NOT_TEXT.into());
    }
    let received = home.opus.webhooks().receive(&slug, body, headers).await?;
    match received {
        Received::New | Received::Already => Ok(said(&Nothing {})),
    }
}

/// The most of an answer that whatever is at the other end of a connection
/// takes at once, whether or not anybody reads it.
const TAKEN_AT_ONCE: usize = 64 * 1024;

/// The place of whoever asks for the file of the application that `rest`
/// names, if it is one a connection may be long in taking.
fn shell_stranger(
    home: &Home,
    arrived: Arrived,
    rest: &[&str],
) -> Result<Option<Stranger>, Refusal> {
    let [hash, below] = rest else {
        return Ok(None);
    };
    let file = home.site.shell.as_ref();
    let file = file.and_then(|shell| shell.app_file(hash, below));
    let is_long = file.is_some_and(|file| file.bytes.len() > TAKEN_AT_ONCE);
    is_long.then(|| arrived.stranger(home)).transpose()
}

/// The screen's own files: the same bytes to whoever asks.
fn shell(
    home: &Home,
    reached: &Reached,
    path: &str,
    rest: &[&str],
) -> Result<Answer, GateRejection> {
    let shell = home.site.shell.as_ref().ok_or(NO_ROUTE)?;
    match rest {
        [] => {
            let page = shell.document(&home.site.directory);
            let page = answer(StatusCode::OK, PAGE, page);
            let page = with(page, OPENER_POLICY, "same-origin");
            Ok(under(with(page, CACHE_CONTROL, "no-cache"), KERNEL_POLICY))
        }
        [hash, below] => {
            let file = shell.app_file(hash, below).ok_or(NO_ROUTE)?;
            let file = answer(StatusCode::OK, file.content_type, file.bytes.clone());
            // Its page has no origin, and reads its own modules all the same.
            // A browser sends no cookie for them.
            let file = with(file, ACCESS_CONTROL_ALLOW_ORIGIN, "*");
            let file = with(file, CACHE_CONTROL, FOR_GOOD);
            Ok(under(file, &app_policy(&reached.address(), hash)))
        }
        _ => {
            let script = shell.script(path).ok_or(NO_ROUTE)?;
            let script = answer(StatusCode::OK, SCRIPT, script);
            Ok(with(script, CACHE_CONTROL, FOR_GOOD))
        }
    }
}

#[derive(Serialize)]
pub(crate) struct Nothing {}

/// The object `body` spells.
pub(crate) fn object<'b, T: Deserialize<'b>>(body: &'b [u8]) -> Result<T, Refusal> {
    let is_object = body.trim_ascii_start().starts_with(b"{");
    let read = is_object.then(|| serde_json::from_slice(body).ok());
    read.flatten().ok_or(NOT_JSON)
}

/// One operation: its arguments are the body, and what goes beside them its
/// headers. One with a place that `takes_away` has to do that, and no more.
async fn call(
    home: &Home,
    asking: &Asking,
    caller: &Caller,
    (name, takes_away): (OpName, bool),
    request: Request<Arriving>,
) -> Result<Answer, GateRejection> {
    let beside = |header: &HeaderName| {
        let value = site::only(request.headers(), header);
        value.map(|value| value.map(str::to_owned))
    };
    let idem = beside(&IDEMPOTENCY_KEY).map_err(|()| KEY_UNREADABLE)?;
    // What is no key is refused here, before anything of the home has read
    // it or written it down.
    if idem
        .as_deref()
        .is_some_and(|key| IdempotencyKey::parse(key).is_none())
    {
        return Err(KEY_UNREADABLE.into());
    }
    let confirmation = beside(&CONFIRMATION).map_err(|()| NOT_JSON)?;
    let confirmation = confirmation.map(|card| CardId::parse(&card));
    let confirmation = confirmation.transpose().map_err(|_| NOT_JSON)?;
    let within = match takes_away {
        true => TAKES_AWAY_WITHIN,
        false => BODY_WITHIN,
    };
    let body = body_of(request, JSON, (MAX_CALL_BYTES, within)).await?;
    let args: Box<RawValue> = object(&body)?;
    let call = RawCall {
        idem,
        confirmation,
        ..RawCall::new(args.into())
    };
    let gate = home.sanctum.gate();
    if takes_away && !gate.only_takes_away(caller, &name, &call).await {
        return Err(kernel::BUSY.into());
    }
    let ends_one = name == SessionEnd::NAME;
    let answered = gate.dispatch(caller, name, call).await?;
    let answer = Box::<str>::from(answered.answer);
    let mut answer = json(StatusCode::OK, String::from(answer));
    // Where it was the page's own that ended, it keeps its cookie no more.
    let is_over = |session: &sanctum::Session| session.revoked().is_cancelled();
    let signs_out = ends_one && caller.session().is_some_and(is_over);
    if let Some(page) = asking.page().filter(|_| signs_out) {
        answer.headers_mut().insert(SET_COOKIE, site::forgets(page));
    }
    Ok(answer)
}

/// Makes a request a WebSocket, which `carries` has from then on: `/sync`,
/// a device's channel or the link's. Whether what was presented lets anyone
/// in is said over it. Which page asks was held to before: a browser lets
/// any page open one, and sends the home's cookie along. `agreed` is the
/// protocol the socket speaks, where its request offered one.
fn upgraded<C, F, W>(
    home: &Arc<Home>,
    mut request: Request<Arriving>,
    agreed: Option<(HeaderName, &'static str)>,
    carries: F,
) -> Result<Answer, GateRejection>
where
    C: AsyncConn,
    F: FnOnce(Arc<Home>, C, Bytes) -> W + Send + 'static,
    W: Future<Output = ()> + Send + 'static,
{
    let Some(accept) = socket::accepts(request.headers()) else {
        let mut plain = refused(&NO_ROUTE.into());
        *plain.status_mut() = StatusCode::UPGRADE_REQUIRED;
        let plain = with(plain, CONNECTION, "upgrade");
        return Ok(with(plain, UPGRADE, "websocket"));
    };
    if home.closing().is_cancelled() {
        return Err(CLOSING.into());
    }
    let upgraded = hyper::upgrade::on(&mut request);
    let (held, one) = (home.clone(), home.opened());
    let work = async move {
        // One that did not become a socket was cut on the way.
        let Ok(upgraded) = upgraded.await else {
            return;
        };
        // A socket holds whoever is there to its own time.
        if let Ok(parts) = upgraded.downcast::<Io<Taking<C>>>() {
            carries(held, parts.io.0.connection, parts.read_buf).await;
        }
        drop(one);
    };
    home.tasks.effect("socket", Box::pin(work));
    let mut switches = Response::new(Whole::default());
    *switches.status_mut() = StatusCode::SWITCHING_PROTOCOLS;
    switches.headers_mut().insert(SEC_WEBSOCKET_ACCEPT, accept);
    let switches = with(switches, CONNECTION, "upgrade");
    let switches = with(switches, UPGRADE, "websocket");
    Ok(match agreed {
        Some((name, protocol)) => with(switches, name, protocol),
        None => switches,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_refusal_says_why_with_its_class_s_status_and_is_kept_nowhere() {
        let card = CardId::mint(1, [1; 10]);
        for (why, status) in [
            (GateRejection::from(NO_ROUTE), 404),
            (IN_A_FRAME.into(), 403),
            (ANOTHER_ORIGIN.into(), 403),
            (NOT_JSON.into(), 400),
            (GateRejection::confirm(card), 428),
        ] {
            let answer = refused(&why);
            assert_eq!(answer.status().as_u16(), status, "{why}");
            let headers = answer.headers();
            assert_eq!(headers[CACHE_CONTROL], "no-store");
            assert_eq!(headers[X_CONTENT_TYPE_OPTIONS], "nosniff");
            assert_eq!(headers[REFERRER_POLICY], "no-referrer");
        }
    }

    #[test]
    fn a_policy_that_is_no_header_serves_nothing() {
        let page = || answer(StatusCode::OK, PAGE, "<p>");
        assert_eq!(under(page(), "default-src 'none'").status(), 200);
        assert_eq!(under(page(), "default-src\n'none'").status(), 404);
    }
}
