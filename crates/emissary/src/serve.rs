// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What each route answers.
//!
//! A request is looked at in one order: which home and which page it is
//! for, then what it presents, and only then its body.

use std::convert::Infallible;
use std::sync::Arc;
use std::time::Duration;

use hyper::body::{Bytes, Incoming};
use hyper::header::{
    ACCESS_CONTROL_ALLOW_ORIGIN, ALLOW, CACHE_CONTROL, CONNECTION, CONTENT_SECURITY_POLICY,
    CONTENT_TYPE, HeaderName, HeaderValue, REFERRER_POLICY, SEC_WEBSOCKET_ACCEPT, SET_COOKIE,
    UPGRADE, X_CONTENT_TYPE_OPTIONS,
};
use hyper::{HeaderMap, Request, Response, StatusCode};
use prima::{
    AdmissionEntry, CardId, Class, FrameId, GateRejection, Ingress, OpName, Peer, Reason, Refusal,
    Stage,
};
use sanctum::{Caller, Client, RawCall, SignInAnswer};
use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;
use tokio::time::timeout;

use crate::io::{self, Io, Unread, Whole};
use crate::kernel::{self, Asking};
use crate::routes::{self, Admission, Door, Found};
use crate::site::{self, ANOTHER_HOST, ANOTHER_ORIGIN, Presented, Reached};
use crate::{AsyncConn, Home, mcp, socket};

/// The most a call's body spans (`emissary.md` §4.11), and a sign-in's.
const MAX_CALL_BYTES: usize = 1024 * 1024;
const MAX_SIGN_IN_BYTES: usize = 64 * 1024;
/// The most a call's key holds. A key is kept with what it was called for,
/// refused or not, by whoever calls.
const MAX_KEY_BYTES: usize = 128;
/// How long a body may take to come.
const BODY_WITHIN: Duration = Duration::from_secs(30);

pub(crate) type Answer = Response<Whole>;

const NO_ROUTE: Refusal = surface(Class::NotFound, "not_found", "There is nothing here.");
const IN_A_FRAME: Refusal = surface(
    Class::Forbidden,
    "not_in_a_frame",
    "This does not open inside another page.",
);
const NOT_JSON: Refusal = surface(
    Class::InvalidArgument,
    "body_unreadable",
    "The body does not read.",
);
const KEY_UNREADABLE: Refusal = surface(
    Class::InvalidArgument,
    "idempotency_key_unreadable",
    "The idempotency key is not one.",
);
const TOO_LARGE: Refusal = surface(
    Class::InvalidArgument,
    "body_too_large",
    "That is more than one request holds.",
);
const TOO_SLOW: Refusal = surface(
    Class::Timeout,
    "body_too_slow",
    "The body took too long to come.",
);

pub(crate) const fn surface(class: Class, reason: &'static str, message: &'static str) -> Refusal {
    Refusal::new(class, Reason::new(reason), message).at(Stage::Surface)
}

const SEC_FETCH_DEST: HeaderName = HeaderName::from_static("sec-fetch-dest");
const OPENER_POLICY: HeaderName = HeaderName::from_static("cross-origin-opener-policy");
const CONNECTION_ALLOWLIST: HeaderName = HeaderName::from_static("connection-allowlist");
const IDEMPOTENCY_KEY: HeaderName = HeaderName::from_static("idempotency-key");
const CONFIRMATION: HeaderName = HeaderName::from_static("cyfr-confirmation");

const JSON: &str = "application/json";
const SCRIPT: &str = "text/javascript; charset=utf-8";
const PAGE: &str = "text/html; charset=utf-8";
/// Whatever is at a path that names what it hashes to is never anything
/// else there.
const FOR_GOOD: &str = "public, max-age=31536000, immutable";

/// What the kernel document is held to (`emissary.md` §4.5).
const KERNEL_POLICY: &str = "default-src 'none'; script-src 'self'; style-src 'self'; \
    connect-src 'self'; frame-src 'self'; frame-ancestors 'none'; form-action 'none'; \
    base-uri 'none'; require-trusted-types-for 'script'";

/// What the application's files are held to. Below a sandbox `'self'` is
/// nowhere, so its own folder is spelled out.
fn app_policy(address: &str, hash: &str) -> String {
    let own = format!("{address}/_app/{hash}/");
    format!(
        "sandbox allow-scripts; default-src 'none'; script-src {own}; style-src {own}; \
         font-src {own}; img-src blob: data:; connect-src 'none'; frame-src 'none'; \
         form-action 'none'; base-uri 'none'"
    )
}

fn answer(status: StatusCode, content_type: &'static str, body: impl Into<Bytes>) -> Answer {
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

fn with(mut answer: Answer, name: HeaderName, value: &'static str) -> Answer {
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
fn json(status: StatusCode, body: String) -> Answer {
    with(answer(status, JSON, body), CACHE_CONTROL, "no-store")
}

pub(crate) fn said(value: &impl Serialize) -> Answer {
    match serde_json::to_string(value) {
        Ok(body) => json(StatusCode::OK, body),
        Err(_) => json(StatusCode::INTERNAL_SERVER_ERROR, "{}".to_owned()),
    }
}

/// Why something was not done, with the status its class has.
pub(crate) fn refused(why: &GateRejection) -> Answer {
    let status = StatusCode::from_u16(why.class().http_status());
    let status = status.unwrap_or(StatusCode::INTERNAL_SERVER_ERROR);
    json(status, serde_json::to_string(why).unwrap_or_default())
}

/// The whole of `request`'s body, as JSON text.
pub(crate) async fn body(request: Request<Incoming>, most: usize) -> Result<Vec<u8>, Refusal> {
    // A form some other page posts can say any other type than this.
    let typed = site::only(request.headers(), &CONTENT_TYPE).ok().flatten();
    let named = typed.and_then(|it| it.split(';').next()).map(str::trim);
    if !named.is_some_and(|named| named.eq_ignore_ascii_case(JSON)) {
        return Err(NOT_JSON);
    }
    match timeout(BODY_WITHIN, io::read(request.into_body(), most)).await {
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

/// Answers one request that came in by an ingress, from whoever is at the
/// other end of its connection.
pub(crate) async fn request<C: AsyncConn>(
    home: &Arc<Home>,
    from: (Ingress, Peer),
    request: Request<Incoming>,
) -> Result<Answer, Infallible> {
    let answered = route::<C>(home, from, request).await;
    Ok(answered.unwrap_or_else(|why| refused(&why)))
}

async fn route<C: AsyncConn>(
    home: &Arc<Home>,
    (ingress, peer): (Ingress, Peer),
    request: Request<Incoming>,
) -> Result<Answer, GateRejection> {
    let (path, headers) = (request.uri().path().to_owned(), request.headers());
    let found = routes::find(request.method(), &path);
    let own_frames = matches!(
        found,
        Found::Route(route, _) if route.opens_in_a_frame()
    );
    // Before anything the request presents is looked at: a page of another
    // site that shows this one in a frame has the browser send its cookies.
    if is_framed(headers) && !own_frames {
        return Err(IN_A_FRAME.into());
    }
    let Some(reached) = home.site.reached(ingress, request.uri(), headers) else {
        let mut elsewhere = refused(&ANOTHER_HOST.into());
        *elsewhere.status_mut() = StatusCode::MISDIRECTED_REQUEST;
        return Ok(elsewhere);
    };
    let (route, rest) = match found {
        Found::Route(route, rest) => (route, rest),
        Found::OtherVerb(verb) => {
            let mut other = refused(&NO_ROUTE.into());
            *other.status_mut() = StatusCode::METHOD_NOT_ALLOWED;
            return Ok(with(other, ALLOW, verb));
        }
        Found::None => return Err(NO_ROUTE.into()),
    };
    match route.admission {
        Admission::Entry(AdmissionEntry::ShellAssets) => shell(home, &reached, &path, &rest),
        Admission::Entry(AdmissionEntry::FrameAssets) => frame(home, &reached, &rest).await,
        Admission::Entry(AdmissionEntry::SignIn) => {
            let client = site::client(ingress, peer, headers);
            sign_in(home, (ingress, client), &reached, request).await
        }
        Admission::Door(Door::Call) => {
            let caller = caller(home, ingress, &reached, headers).await?;
            call(home, &caller, &rest, request).await
        }
        Admission::Door(Door::Mcp) => {
            // Only a key is looked at here, and a cookie never.
            reached.origin(headers)?;
            mcp::answer(home, &Caller::Anonymous(ingress), request).await
        }
        Admission::Door(Door::Sync) => sync::<C>(home, ingress, &reached, request),
        // None of these has a route of Emissary's (`routes::tests`).
        Admission::Entry(
            AdmissionEntry::ChatSignature
            | AdmissionEntry::ChannelPairing
            | AdmissionEntry::HostApi,
        ) => Err(NO_ROUTE.into()),
    }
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
            let file = with(for_anyone(file), CACHE_CONTROL, FOR_GOOD);
            Ok(under(file, &app_policy(&reached.address(), hash)))
        }
        _ => {
            let script = shell.script(path).ok_or(NO_ROUTE)?;
            let script = answer(StatusCode::OK, SCRIPT, script);
            Ok(with(for_anyone(script), CACHE_CONTROL, FOR_GOOD))
        }
    }
}

/// `answer` for a page of any origin to read, a frame's own being none. A
/// browser sends no cookie for it.
fn for_anyone(answer: Answer) -> Answer {
    with(answer, ACCESS_CONTROL_ALLOW_ORIGIN, "*")
}

/// One file of an open frame, by the frame's id alone. No cookie is read
/// here or set, and a frame that ended, one that never was and a file it
/// does not have are answered alike.
async fn frame(home: &Home, reached: &Reached, rest: &[&str]) -> Result<Answer, GateRejection> {
    let [id, path] = rest else {
        return Err(NO_ROUTE.into());
    };
    let shell = home.site.shell.as_ref().ok_or(NO_ROUTE)?;
    let id = FrameId::parse(id).map_err(|_| NO_ROUTE)?;
    let file = match home.compendium.frames().file(id, path).await {
        Ok(file) => file,
        Err(why) if why.class == Class::NotFound => return Err(NO_ROUTE.into()),
        Err(why) => return Err(why.into()),
    };
    let policy = file.policy;
    let bytes = if policy.page() == *path {
        shell.with_sdk(&file.bytes)
    } else {
        file.bytes
    };
    let served = answer(StatusCode::OK, file.content_type, bytes);
    let served = with(
        for_anyone(served),
        CONNECTION_ALLOWLIST,
        "(response-origin)",
    );
    // The frame ends, and with it whatever this path is.
    let served = with(served, CACHE_CONTROL, "no-store");
    let policy = policy.content_security_policy(&reached.address(), id, shell.sdk());
    Ok(under(served, &policy))
}

/// What the sign-in door is asked: for what to sign, or with what was
/// signed.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct SignIn {
    #[serde(default, deserialize_with = "prima::op::present")]
    signed: Option<String>,
}

#[derive(Serialize)]
struct ToSign {
    request: String,
}

#[derive(Serialize)]
struct Nothing {}

async fn sign_in(
    home: &Home,
    (ingress, client): (Ingress, Client),
    reached: &Reached,
    request: Request<Incoming>,
) -> Result<Answer, GateRejection> {
    // It sets a cookie, so the page that asks is the home's own.
    let origin = reached.origin(request.headers())?.ok_or(ANOTHER_ORIGIN)?;
    let body = body(request, MAX_SIGN_IN_BYTES).await?;
    let SignIn { signed } = object(&body)?;
    let people = home.sanctum.people().at(client);
    let Some(signed) = signed else {
        let challenge = people.challenge(&origin).await?;
        return Ok(said(&ToSign {
            request: challenge.request,
        }));
    };
    let answer = SignInAnswer {
        signed,
        origin: origin.clone(),
        ingress,
    };
    let session = people.sign_in(answer).await?;
    let cookie = site::keeps(&session.token, &origin).ok_or(ANOTHER_ORIGIN)?;
    let mut answer = said(&Nothing {});
    answer.headers_mut().insert(SET_COOKIE, cookie);
    Ok(answer)
}

/// The object `body` spells.
fn object<'b, T: Deserialize<'b>>(body: &'b [u8]) -> Result<T, Refusal> {
    let is_object = body.trim_ascii_start().starts_with(b"{");
    let read = is_object.then(|| serde_json::from_slice(body).ok());
    read.flatten().ok_or(NOT_JSON)
}

/// Whoever a call by HTTP is from, by the one thing it presents. A session
/// is the home's own page's alone. What presents nothing that is known here
/// is nobody, and the Gate tells it so.
async fn caller(
    home: &Home,
    ingress: Ingress,
    reached: &Reached,
    headers: &HeaderMap,
) -> Result<Caller, GateRejection> {
    let origin = reached.origin(headers)?;
    let nobody = Caller::Anonymous(ingress);
    let Presented::Cookie = Presented::of(headers) else {
        // This home gives out no key yet, so none that is presented is one.
        return Ok(nobody);
    };
    let origin = origin.ok_or(ANOTHER_ORIGIN)?;
    let Some(token) = site::session_token(headers, &origin) else {
        return Ok(nobody);
    };
    match home
        .sanctum
        .people()
        .session(&token, &origin, ingress)
        .await
    {
        Ok(caller) => Ok(caller.into()),
        Err(why) if why.class == Class::Unauthenticated => Ok(nobody),
        Err(why) => Err(why.into()),
    }
}

/// One operation: its arguments are the body, and what goes beside them its
/// headers.
async fn call(
    home: &Home,
    caller: &Caller,
    rest: &[&str],
    request: Request<Incoming>,
) -> Result<Answer, GateRejection> {
    let name = rest.first().and_then(|name| OpName::parse(name));
    let name = name.ok_or(kernel::NOT_OFFERED)?;
    let beside = |header: &HeaderName| {
        let value = site::only(request.headers(), header);
        value.map(|value| value.map(str::to_owned))
    };
    let idem = beside(&IDEMPOTENCY_KEY).map_err(|()| KEY_UNREADABLE)?;
    if idem.as_deref().is_some_and(|key| !is_key(key)) {
        return Err(KEY_UNREADABLE.into());
    }
    let confirmation = beside(&CONFIRMATION).map_err(|()| NOT_JSON)?;
    let confirmation = confirmation.map(|card| CardId::parse(&card));
    let confirmation = confirmation.transpose().map_err(|_| NOT_JSON)?;
    let body = body(request, MAX_CALL_BYTES).await?;
    let args: Box<RawValue> = object(&body)?;
    let call = RawCall {
        idem,
        confirmation,
        ..RawCall::new(args.into())
    };
    let answered = home.sanctum.gate().dispatch(caller, name, call).await?;
    let answer = Box::<str>::from(answered.answer);
    Ok(json(StatusCode::OK, String::from(answer)))
}

/// Whether `key` is one a call may be made under: visible ASCII with no
/// space in it, no longer than a key is. What is not is refused here, before anything of
/// the home has read it or written it down.
fn is_key(key: &str) -> bool {
    (1..=MAX_KEY_BYTES).contains(&key.len()) && key.bytes().all(|byte| byte.is_ascii_graphic())
}

/// The one WebSocket. Whether a session is one is said over it, and which
/// page asks is held to here: a browser lets any page open one, and sends
/// the home's cookie along.
fn sync<C: AsyncConn>(
    home: &Arc<Home>,
    ingress: Ingress,
    reached: &Reached,
    mut request: Request<Incoming>,
) -> Result<Answer, GateRejection> {
    let headers = request.headers();
    let origin = reached.origin(headers)?;
    let session = match (Presented::of(headers), origin) {
        (Presented::Cookie, None) => return Err(ANOTHER_ORIGIN.into()),
        (Presented::Cookie, Some(origin)) => {
            site::session_token(headers, &origin).map(|token| (origin, token))
        }
        (Presented::Key | Presented::Nothing, _) => None,
    };
    let Some(accept) = socket::accepts(headers) else {
        let mut plain = refused(&NO_ROUTE.into());
        *plain.status_mut() = StatusCode::UPGRADE_REQUIRED;
        let plain = with(plain, CONNECTION, "upgrade");
        return Ok(with(plain, UPGRADE, "websocket"));
    };
    let upgraded = hyper::upgrade::on(&mut request);
    let (held, asking) = (home.clone(), Asking { ingress, session });
    let one = home.opened();
    let work = async move {
        // One that did not become a socket was cut on the way.
        let Ok(upgraded) = upgraded.await else {
            return;
        };
        if let Ok(parts) = upgraded.downcast::<Io<C>>() {
            kernel::carry(held, parts.io.0, parts.read_buf, asking).await;
        }
        drop(one);
    };
    home.tasks.effect("sync.socket", Box::pin(work));
    let mut switches = Response::new(Whole::default());
    *switches.status_mut() = StatusCode::SWITCHING_PROTOCOLS;
    switches.headers_mut().insert(SEC_WEBSOCKET_ACCEPT, accept);
    let switches = with(switches, CONNECTION, "upgrade");
    Ok(with(switches, UPGRADE, "websocket"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_key_is_short_visible_ascii_without_a_space() {
        let longest = "k".repeat(MAX_KEY_BYTES);
        for key in ["k", "order-17/a~!", "01a09fee-045b-770b-b745", &longest] {
            assert!(is_key(key), "{key:?}");
        }
        let longer = "k".repeat(MAX_KEY_BYTES + 1);
        for key in [
            "", " ", "k 1", "k\tk", "k\u{7f}", "k\u{0}", "cl\u{e9}", &longer,
        ] {
            assert!(!is_key(key), "{key:?}");
        }
    }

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
