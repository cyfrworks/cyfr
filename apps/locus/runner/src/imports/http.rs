// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr:host/http`: a reagent's request, sent through the relay and
//! answered once its head arrives, its body a `stream<u8>` the reagent
//! reads as it arrives and its end a `future`.
//!
//! The runner carries none of the edge's egress policy (section 5.4 of
//! the plan, D5 (a)): each refusal is decided once, at the hop that owns
//! it. In its first poll a request is read against its room (its method is
//! one of the seven a relay's frame carries, by its type): a URL whose
//! scheme is neither http nor https is refused `scheme_blocked`, a URL with no host
//! or with credentials `invalid_request`, and a head past the relay's
//! bounds (`crate::relay::MAX_HEADERS` headers, each name and value at its
//! bound, the URL at its) or a body past the node's `max_request_size`, or
//! past the relay's body bound, `request_too_large`. Then it takes its
//! permits, a post's and a fetch's, and its argument's room, or is refused
//! at once; the run's redirect entry for its URL is taken too, and the
//! run's next ask number (`super::guarded`), the request's own: a
//! redirect's hop is a request of its own, under a number of its own.
//! Then:
//!
//! - **A pinned request** asks CYFR for its pin (`egress_pin`) under its
//!   number, waiting while CYFR asks the person (`super::guarded`), which
//!   decides the host against the edge's domains (`domain_blocked`) and
//!   its address (`private_ip_blocked`, `dns_error`), and a redirect's hop
//!   against the pin it came from (`redirect_credentials`), and records
//!   each refusal itself; the runner records none of them again. A pin
//!   naming another scheme, host or port than the URL's, a hop's pin on
//!   another origin than its `from`'s, or an answer `Prima.PinnedTarget`
//!   would not read, is refused by the runner as its own. The request goes
//!   through the relay naming the pin, and the relay's service end decides
//!   its method, scheme, headers (those that frame, route or override a
//!   request among them) and size, takes it from the consented rate and
//!   asks CYFR again before it connects. A pinned request may carry a
//!   header the reagent built from a credential disclosed to it.
//! - **An attached request** (one naming a `connection`) asks for no pin:
//!   it is built as `Prima.AttachedRequest` builds one and read back as
//!   CYFR reads it, so a credential header (`credential_header_refused`)
//!   or a header that frames, routes or overrides it is refused here by
//!   shape, and so is a body past what one host call carries. The relay
//!   checks it and CYFR makes it, attaching the credential, so none enters
//!   the runner; CYFR's answer comes back as frames sealed for the attempt
//!   and the request's `call_id`, and its refusal as its own type and
//!   sentence, both read as they arrive (`crate::relay`). Its frame carries
//!   its number; refused `asked`, it waits on that question and is sent
//!   again under the same number with a fresh `call_id`, so the import
//!   keeps the guest's headers and body until CYFR answers otherwise, and
//!   each frame holds a copy of them.
//!
//! The runner records the relay's refusals (`record_denial`), and its own
//! refusals of a scheme, a method or a size, of the types CYFR records
//! (`RECORDED`), with the request's own permit.
//!
//! **The answer.** `send` answers once the head arrives, within the node's
//! timeout and the relay's grace. A request refused before anything was
//! done is answered `refused`: by the runner, by CYFR's pin or its refusal
//! of an attached request, the person's no among them (`line_denied`), or
//! by the relay before it connects, of its rule or its pin
//! (`nothing_done`). One done or begun that did not succeed is
//! answered `failed`: its timeout, the transport's failure, CYFR's `error`
//! frame, an answer past its size, and a host CYFR looked up and found no
//! address for, wherever CYFR says so (`Refusal::answered`). The body is a
//! stream whose producer writes no more than each of the guest's reads asks
//! for, taking it from the relay's inbox and granting it back as credit, so
//! a guest that reads slowly holds the service's connection waiting and the
//! runner at most one credit of the body. A body past the node's
//! `max_response_size` ends there, and its end says so. Dropping the body
//! ends the guest's reading: the fetch drains in the relay and keeps its
//! permits until it ends (`crate::relay::Fetch`). A redirecting answer
//! (`3xx` with a `Location`) is answered as it is: the guest's next request
//! to where it points, its scheme and host in any case, is the redirect's
//! next hop from this request's pin, and the run keeps its latest
//! `MAX_HOPS`.
//!
//! What an answer means for its attempt is recorded when it arrives,
//! whether or not its guest reads it (`Watcher`): its `http.request`
//! event when its head arrives (or with `error` when it ends with none),
//! sent from the watcher's own task in no order among the run's requests,
//! and the relay's refusal reported to CYFR; an attached answer lost or
//! uncertain leaves the relay in doubt, so its runner is not reused.
//!
//! The guest's URL, headers and body, which may carry its credentials, are
//! held in cleared types from their reading to their sending, refusal or
//! drop; the values the generated binding takes and gives are Wasmtime's,
//! freed unwiped beside the guest's own copy.

use std::collections::VecDeque;
use std::pin::Pin as Pinned;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, Weak};
use std::task::{Context, Poll};
use std::time::{Duration, Instant};

use serde_json::Value;
use wasmtime::StoreContextMut;
use wasmtime::component::{
    Accessor, Destination, FutureReader, HasSelf, StreamProducer, StreamReader, StreamResult,
};
use zeroize::Zeroizing;

use super::bindings::cyfr::host::http::{self, Method, Request, Response};
use super::{Error, Guest, Run, Ticket, args, ended, guarded, run_of};
use crate::auth::FrameReader;
use crate::authority::Limits;
use crate::budget;
use crate::control::{Event, Meta};
use crate::host::{Outcome, Reading};
use crate::relay::{Ended, Fetch, Header, Headers, Opener, Outgoing, Taken, Unfetched, Watch};
use crate::wire::encode_base64url;
use crate::words;

/// How much longer than the node's timeout a fetch waits for the relay's
/// next word, which the relay bounds by that timeout itself.
pub const RELAY_GRACE: Duration = Duration::from_secs(5);

/// The longest a connection to a pinned address may take
/// (`Prima.Network.connect_timeout_ms/0`).
pub const CONNECT_TIMEOUT_MS: u64 = 5_000;

/// The redirects an attempt keeps before its guest follows them; the
/// oldest is forgotten first.
pub const MAX_HOPS: usize = 8;

/// The headers a guest's request may not set: those that frame or route a
/// request, those that override its method or target or claim a forwarded
/// origin, and every name with an override's prefix
/// (`contracts/vectors/host_api.json`'s `framing_headers`, `override_headers`
/// and `override_prefixes`). An attached request's are refused here, by
/// shape; a pinned request's by the relay.
pub const FRAMING_HEADERS: [&str; 10] = [
    "host",
    "content-length",
    "transfer-encoding",
    "connection",
    "keep-alive",
    "te",
    "trailer",
    "upgrade",
    "proxy-connection",
    "expect",
];
pub const OVERRIDE_HEADERS: [&str; 16] = [
    "x-http-method-override",
    "x-http-method",
    "x-method-override",
    "x-original-url",
    "x-rewrite-url",
    "x-original-host",
    "x-host",
    "x-forwarded-host",
    "x-forwarded-proto",
    "x-forwarded-port",
    "x-forwarded-prefix",
    "x-forwarded-server",
    "forwarded",
    "via",
    "x-real-ip",
    "true-client-ip",
];
pub const OVERRIDE_PREFIXES: [&str; 1] = ["x-forwarded-"];

/// The headers that carry a credential, which an attached request never
/// sets (`contracts/vectors/host_api.json`'s `credential_headers`).
pub const CREDENTIAL_HEADERS: [&str; 7] = [
    "authorization",
    "cookie",
    "proxy-authorization",
    "x-api-key",
    "x-auth-token",
    "x-access-token",
    "x-csrf-token",
];

/// The pin refusals the relay names a fetch's end by, each `pin_` and its
/// reason: CYFR's (`crate::host::PIN_REFUSALS`) and the service's own
/// (`Prima.RunnerRelay.pin_code/1`). Any other `pin_` code is a transport's.
pub const PIN_WHYS: [&str; 14] = [
    "domain",
    "denied",
    "metadata",
    "resolution",
    "redirect_credentials",
    "malformed",
    "asked",
    "line_denied",
    "spent",
    "call_mismatch",
    "unavailable",
    "lost",
    "elsewhere",
    "expired",
];

// ============================================================================
// The types a runner answers its guest
// ============================================================================

/// Every error type the runner answers a guest's HTTP import with, beside
/// CYFR's own, which an attached request's refusal carries as given.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    InvalidRequest,
    CredentialHeaderRefused,
    RequestTooLarge,
    ResponseTooLarge,
    DomainBlocked,
    MethodBlocked,
    SchemeBlocked,
    RateLimited,
    PrivateIpBlocked,
    DnsError,
    RedirectCredentials,
    Timeout,
    RequestFailed,
    HttpError,
    LineDenied,
}

impl Kind {
    /// Every kind.
    pub const ALL: [Kind; 15] = [
        Kind::InvalidRequest,
        Kind::CredentialHeaderRefused,
        Kind::RequestTooLarge,
        Kind::ResponseTooLarge,
        Kind::DomainBlocked,
        Kind::MethodBlocked,
        Kind::SchemeBlocked,
        Kind::RateLimited,
        Kind::PrivateIpBlocked,
        Kind::DnsError,
        Kind::RedirectCredentials,
        Kind::Timeout,
        Kind::RequestFailed,
        Kind::HttpError,
        Kind::LineDenied,
    ];

    pub fn name(self) -> &'static str {
        match self {
            Kind::InvalidRequest => "invalid_request",
            Kind::CredentialHeaderRefused => "credential_header_refused",
            Kind::RequestTooLarge => "request_too_large",
            Kind::ResponseTooLarge => "response_too_large",
            Kind::DomainBlocked => "domain_blocked",
            Kind::MethodBlocked => "method_blocked",
            Kind::SchemeBlocked => "scheme_blocked",
            Kind::RateLimited => "rate_limited",
            Kind::PrivateIpBlocked => "private_ip_blocked",
            Kind::DnsError => "dns_error",
            Kind::RedirectCredentials => "redirect_credentials",
            Kind::Timeout => "timeout",
            Kind::RequestFailed => "request_failed",
            Kind::HttpError => "http_error",
            Kind::LineDenied => "line_denied",
        }
    }
}

/// The refusals CYFR records when the runner reports them
/// (`Opus.Host.Storage`'s denials): the relay's, and the runner's own of a
/// scheme, a method or a size. Every other refusal is the guest's to read
/// and no one's to record.
pub const RECORDED: [Kind; 7] = [
    Kind::DomainBlocked,
    Kind::MethodBlocked,
    Kind::SchemeBlocked,
    Kind::RequestTooLarge,
    Kind::ResponseTooLarge,
    Kind::PrivateIpBlocked,
    Kind::RateLimited,
];

/// A refusal the guest is answered: its type and sentence, and whether
/// CYFR decided it, and so recorded it already.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Refusal {
    pub kind: String,
    pub message: String,
    pub by_cyfr: bool,
}

impl Refusal {
    /// Whether the runner reports this refusal to CYFR for its record.
    pub fn recorded(&self) -> bool {
        !self.by_cyfr && RECORDED.iter().any(|kind| kind.name() == self.kind)
    }

    /// Whether it is of `kind` and the runner's own.
    pub fn is(&self, kind: Kind) -> bool {
        !self.by_cyfr && self.kind == kind.name()
    }

    /// Whether CYFR looked the host up and found no address for it: the
    /// network's failure, not the grant's refusal. The runner's own
    /// refusals of a pin it could not take share the type and are not.
    fn unresolved(&self) -> bool {
        self.by_cyfr && self.kind == Kind::DnsError.name()
    }

    /// The guest's error for it: `refused` when `nothing_done` and the
    /// host was not looked up in vain, `failed` otherwise.
    pub fn answered(self, nothing_done: bool) -> Error {
        if nothing_done && !self.unresolved() {
            super::refused(&self.kind, self.message)
        } else {
            super::failed(&self.kind, self.message)
        }
    }
}

/// The runner's own refusal of `kind`.
pub fn refusal(kind: Kind, message: impl Into<String>) -> Refusal {
    Refusal {
        kind: kind.name().to_owned(),
        message: message.into(),
        by_cyfr: false,
    }
}

// A refusal CYFR decided, and recorded already: of a kind of the runner's
// vocabulary for a pin, or of CYFR's own for an attached request.
fn cyfr(kind: &str, message: impl Into<String>) -> Refusal {
    Refusal {
        kind: kind.to_owned(),
        message: message.into(),
        by_cyfr: true,
    }
}

/// The purpose a request's pin and an attached request name: every
/// answer is read as it arrives.
const PURPOSE: &str = "fetch";

/// A guest's request, read: what it is sent as. Its URL, headers and body
/// are the guest's and are cleared when it is dropped.
pub struct Asked {
    pub method: String,
    pub url: Zeroizing<String>,
    /// The URL's host as the guest wrote it, which sentences and events
    /// name.
    pub host: String,
    pub(super) origin: Origin,
    /// The URL as `Url::canonical` spells it, by which a redirect's hop is
    /// known.
    pub(super) canonical: Zeroizing<String>,
    /// The path and query the relay's fetch names.
    pub(super) path: Zeroizing<String>,
    pub(super) headers: Headers,
    pub(super) body: Zeroizing<Vec<u8>>,
    pub(super) connection: Option<String>,
}

/// A scheme, host and effective port: what a pin names and a redirect
/// keeps to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Origin {
    pub scheme: String,
    /// Lowercase, an IPv6 literal without its brackets.
    pub host: String,
    pub port: u16,
}

impl Origin {
    /// Whether `other` is this origin, an IPv6 literal however it is
    /// spelled (`Prima.Network.same_origin?/2`).
    pub fn same(&self, other: &Origin) -> bool {
        self.scheme == other.scheme
            && self.port == other.port
            && match (
                self.host.parse::<std::net::Ipv6Addr>(),
                other.host.parse::<std::net::Ipv6Addr>(),
            ) {
                (Ok(a), Ok(b)) => a == b,
                _ => self.host == other.host,
            }
    }
}

/// A pin CYFR answered: its id and the origin it names.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Pin {
    pub id: String,
    pub origin: Origin,
}

/// A redirect an attempt received: where it points, as `Url::canonical`
/// spells it, and the pin the redirecting answer came from.
pub type Hop = (Zeroizing<String>, Pin);

// ============================================================================
// Reading a guest's request
// ============================================================================

/// The name a frame carries for `method`.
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

/// The bytes a request crossed with: its URL, its headers and its body.
pub fn lifted_bytes(request: &Request) -> u64 {
    (request.url.len()
        + request
            .headers
            .iter()
            .map(|(name, value)| name.len() + value.len())
            .sum::<usize>()
        + request.body.len()
        + request.connection.as_ref().map_or(0, String::len)) as u64
}

/// The guest's `request` read against its room: what it is sent as, or
/// its refusal. Its URL, headers and body move into cleared types.
pub fn requested(request: Request, limits: &Limits) -> Result<Asked, Refusal> {
    let Request {
        method,
        url,
        headers,
        body,
        connection,
    } = request;
    let url = Zeroizing::new(url);
    let headers = Headers(headers);
    let body = Zeroizing::new(body);
    let method = method_name(method);
    let too_large = |message: &str| refusal(Kind::RequestTooLarge, message);
    // The head at the relay's bounds passes; one header or byte more is
    // refused here, before anything is posted.
    if url.len() > crate::relay::MAX_URL_BYTES {
        return Err(too_large(words::URL_TOO_LONG));
    }
    if headers.0.len() > crate::relay::MAX_HEADERS {
        return Err(too_large(words::TOO_MANY_HEADERS));
    }
    for (name, value) in &headers.0 {
        if name.is_empty() {
            return Err(refusal(Kind::InvalidRequest, words::BAD_HEADERS));
        }
        if name.len() > crate::relay::MAX_HEADER_NAME_BYTES
            || value.len() > crate::relay::MAX_HEADER_VALUE_BYTES
        {
            return Err(too_large(words::HEADER_TOO_LONG));
        }
    }
    if body.len() as u64 > limits.max_request_size || body.len() > crate::relay::MAX_BODY_BYTES {
        return Err(too_large(words::REQUEST_TOO_LARGE));
    }
    let parts = Url::parse(&url).ok_or_else(|| refusal(Kind::InvalidRequest, words::BAD_URL))?;
    let Some(host) = parts.host.as_deref().filter(|host| !host.is_empty()) else {
        return Err(refusal(Kind::InvalidRequest, words::NO_HOSTNAME));
    };
    let host = host.to_owned();
    if parts.userinfo.is_some() {
        return Err(refusal(Kind::InvalidRequest, words::URL_CREDENTIALS));
    }
    // No edge's egress names a scheme but http and https: any other, or
    // none, is refused as the scheme it is, before any pin, and recorded.
    match parts.scheme.as_deref() {
        Some("http" | "https") => {}
        other => {
            return Err(refusal(Kind::SchemeBlocked, words::scheme_blocked(other)));
        }
    }
    let origin = parts
        .origin()
        .ok_or_else(|| refusal(Kind::InvalidRequest, words::BAD_URL))?;
    Ok(Asked {
        method: method.to_owned(),
        canonical: parts.canonical(),
        path: parts.path_and_query(),
        url,
        host,
        origin,
        headers,
        body,
        connection,
    })
}

// ============================================================================
// URLs, as Elixir's `URI` reads, writes and merges them
// ============================================================================

/// A part of a URL, which may carry a credential: cleared when dropped.
type Part = Option<Zeroizing<String>>;

fn part(text: Option<&str>) -> Part {
    text.map(|text| Zeroizing::new(text.to_owned()))
}

/// A URL's parts as `URI.parse/1` reads them, with its port.
#[derive(Clone, PartialEq, Eq)]
pub struct Url {
    pub scheme: Option<String>,
    pub userinfo: Part,
    /// Without brackets.
    pub host: Option<String>,
    /// The port the URL names, as text, when it names one.
    pub port: Option<String>,
    pub path: Part,
    pub query: Part,
    pub fragment: Part,
}

impl Url {
    /// The parts of `text`, or none for a port that is no number.
    pub fn parse(text: &str) -> Option<Url> {
        let uri = crate::wire::parse_uri(text);
        let port = uri.port.filter(|port| !port.is_empty());
        if port.is_some_and(|port| !port.bytes().all(|b| b.is_ascii_digit())) {
            return None;
        }
        Some(Url {
            scheme: uri.scheme,
            userinfo: part(uri.userinfo),
            host: uri.host.map(str::to_owned),
            port: port.map(str::to_owned),
            path: part(uri.path),
            query: part(uri.query),
            fragment: part(uri.fragment),
        })
    }

    /// The scheme's default port.
    fn default_port(&self) -> Option<u16> {
        match self.scheme.as_deref() {
            Some("http") => Some(80),
            Some("https") => Some(443),
            _ => None,
        }
    }

    /// The effective port: the URL's own, or its scheme's default.
    fn effective_port(&self) -> Option<u16> {
        match &self.port {
            Some(port) => port.parse::<u16>().ok().filter(|port| *port > 0),
            None => self.default_port(),
        }
    }

    /// The origin a pin of this URL names, for an `http` or `https` URL
    /// with a host.
    pub fn origin(&self) -> Option<Origin> {
        let scheme = self.scheme.clone()?;
        Some(Origin {
            port: self.effective_port()?,
            host: self.host.as_deref()?.to_ascii_lowercase(),
            scheme,
        })
    }

    /// The path and query a fetch names: `/` for none.
    pub fn path_and_query(&self) -> Zeroizing<String> {
        let path = self.path.as_deref().map_or("", String::as_str);
        let query = self.query.as_deref().map(String::as_str);
        let mut text = Zeroizing::new(String::with_capacity(
            path.len().max(1) + query.map_or(0, |query| query.len() + 1),
        ));
        text.push_str(if path.is_empty() { "/" } else { path });
        if let Some(query) = query {
            text.push('?');
            text.push_str(query);
        }
        text
    }

    /// Whether this is a URL a guest's request may name
    /// (`Prima.Network.parse_url/1`).
    pub fn admissible(&self) -> bool {
        matches!(self.scheme.as_deref(), Some("http" | "https"))
            && self.host.as_deref().is_some_and(|host| !host.is_empty())
            && self.userinfo.is_none()
    }

    /// The URL as `URI.to_string/1` writes it, its host lowercased, so a
    /// redirect's hop is known however the guest's library spells its
    /// scheme and host: the port only when it is not the scheme's default,
    /// an IPv6 host in brackets.
    pub fn canonical(&self) -> Zeroizing<String> {
        // The most it can take, each part with its mark, the host with its
        // brackets and a port of five digits: reserved once, so it never
        // moves.
        let mut text = Zeroizing::new(String::with_capacity(
            [&self.userinfo, &self.path, &self.query, &self.fragment]
                .iter()
                .map(|part| part.as_deref().map_or(0, String::len) + 1)
                .sum::<usize>()
                + self.scheme.as_deref().map_or(0, str::len)
                + 1
                + self.host.as_deref().map_or(0, str::len)
                + 2
                + 2
                + 6,
        ));
        if let Some(scheme) = &self.scheme {
            text.push_str(scheme);
            text.push(':');
        }
        if let Some(host) = &self.host {
            text.push_str("//");
            if let Some(userinfo) = &self.userinfo {
                text.push_str(userinfo);
                text.push('@');
            }
            let host = host.to_ascii_lowercase();
            if host.contains(':') {
                text.push('[');
                text.push_str(&host);
                text.push(']');
            } else {
                text.push_str(&host);
            }
            if let Some(port) = self.effective_port()
                && Some(port) != self.default_port()
            {
                text.push(':');
                text.push_str(&port.to_string());
            }
        }
        for (mark, part) in [("", &self.path), ("?", &self.query), ("#", &self.fragment)] {
            if let Some(part) = part {
                text.push_str(mark);
                text.push_str(part);
            }
        }
        text
    }

    /// `reference` resolved against this URL, as `URI.merge/2` resolves it
    /// (RFC 3986, section 5.2).
    pub fn merge(&self, reference: &Url) -> Url {
        let removed = |path: &Part| -> Part {
            path.as_deref()
                .map(|path| Zeroizing::new(remove_dot_segments(path)))
        };
        if reference.scheme.is_some() {
            return Url {
                path: removed(&reference.path),
                ..reference.clone()
            };
        }
        if reference.host.is_some() {
            return Url {
                scheme: self.scheme.clone(),
                path: removed(&reference.path),
                ..reference.clone()
            };
        }
        let (path, query) = match reference.path.as_deref().map(String::as_str) {
            None | Some("") => (
                self.path.clone(),
                reference.query.clone().or_else(|| self.query.clone()),
            ),
            Some(path) if path.starts_with('/') => {
                (removed(&reference.path), reference.query.clone())
            }
            Some(path) => {
                let base = self.path.as_deref().map_or("", String::as_str);
                let merged = Zeroizing::new(match base.rfind('/') {
                    Some(slash) => format!("{}{path}", &base[..=slash]),
                    None if self.host.is_some() => format!("/{path}"),
                    None => path.to_owned(),
                });
                (
                    Some(Zeroizing::new(remove_dot_segments(&merged))),
                    reference.query.clone(),
                )
            }
        };
        Url {
            scheme: self.scheme.clone(),
            userinfo: self.userinfo.clone(),
            host: self.host.clone(),
            port: self.port.clone(),
            path,
            query,
            fragment: reference.fragment.clone(),
        }
    }
}

/// RFC 3986, section 5.2.4: `.` and `..` segments removed from `path`, in
/// one pass over it. The input is the rest of `path`, after a `/` the
/// algorithm put back when `lead` is set; each segment the output takes is
/// kept as a unit with its leading `/`, so a `..` removes the last unit.
pub fn remove_dot_segments(path: &str) -> String {
    let mut rest = path;
    let mut lead = false;
    let mut units: Vec<(bool, &str)> = Vec::new();
    loop {
        if !lead {
            if let Some(after) = rest.strip_prefix("../") {
                rest = after;
                continue;
            }
            if let Some(after) = rest.strip_prefix("./") {
                rest = after;
                continue;
            }
            if rest == "." || rest == ".." {
                break;
            }
        }
        let (slash, after) = if lead {
            (true, rest)
        } else if let Some(after) = rest.strip_prefix('/') {
            (true, after)
        } else {
            (false, rest)
        };
        if slash {
            if let Some(next) = after.strip_prefix("./") {
                (rest, lead) = (next, true);
                continue;
            }
            if after == "." {
                (rest, lead) = ("", true);
                continue;
            }
            if let Some(next) = after.strip_prefix("../") {
                (rest, lead) = (next, true);
                units.pop();
                continue;
            }
            if after == ".." {
                (rest, lead) = ("", true);
                units.pop();
                continue;
            }
        } else if after.is_empty() {
            break;
        }
        let end = after.find('/').unwrap_or(after.len());
        units.push((slash, &after[..end]));
        (rest, lead) = (&after[end..], false);
    }
    let mut out = String::with_capacity(path.len() + 1);
    for (slash, segment) in units {
        if slash {
            out.push('/');
        }
        out.push_str(segment);
    }
    out
}

// ============================================================================
// Sending a request
// ============================================================================

/// A request sent: the fetch the guest's import owns, and the pin a pinned
/// one was sent on.
pub struct Sent {
    pub fetch: Fetch,
    pub pin: Option<Pin>,
}

/// Send `asked` under `ticket` and its number `ask_no`, from the redirect
/// `from` when it is one: its pin asked, or its attached request built and
/// read, then its fetch through the relay, whose entry holds the ticket
/// until the fetch ends. A refusal is the guest's, already recorded by
/// CYFR when CYFR decided it; an `Err` of the outer result ends the run.
pub(super) async fn send(
    run: &Run,
    asked: &mut Asked,
    ask_no: u64,
    from: Option<Pin>,
    ticket: &Ticket,
) -> wasmtime::Result<Result<Sent, Refusal>> {
    let host = run.host.clone();
    let (frame, opener, pin) = match asked.connection.clone() {
        Some(connection) => match attached(host.attempt(), asked, ask_no, &connection) {
            Ok((frame, call_id)) => (
                frame,
                Some(Opener {
                    frames: FrameReader::new(&host.keys().seal, &call_id),
                    keys: host.keys().clone(),
                }),
                None,
            ),
            Err(refused) => return Ok(Err(refused)),
        },
        None => {
            let pin = match pinned(run, asked, ask_no, from, ticket).await? {
                Ok(pin) => pin,
                Err(refused) => return Ok(Err(refused)),
            };
            // The body moves into the frame, which clears it as it drops,
            // so the runner holds one copy of it.
            let frame = Outgoing::PinnedFetch {
                attempt: host.attempt().to_owned(),
                pin: pin.id.clone(),
                method: asked.method.clone(),
                path: (*asked.path).clone(),
                headers: std::mem::take(&mut asked.headers.0),
                body: std::mem::take(&mut *asked.body),
            };
            (frame, None, Some(pin))
        }
    };
    let held: Box<dyn std::any::Any + Send + Sync> = Box::new(ticket.clone());
    match host.relay().fetch(frame, opener, Some(held)).await {
        Ok(fetch) => Ok(Ok(Sent { fetch, pin })),
        Err(Unfetched::Busy) => Ok(Err(refusal(
            Kind::RequestFailed,
            words::requests_in_flight(crate::relay::MAX_FETCHES),
        ))),
        Err(Unfetched::Invalid(_)) => Ok(Err(refusal(Kind::InvalidRequest, words::UNSENDABLE))),
        Err(Unfetched::Closed) => Ok(Err(refusal(
            Kind::HttpError,
            words::http_failed("relay_closed"),
        ))),
    }
}

/// Take the run's redirect entry for `canonical`, the one whose `Location`
/// points there: its pin, from which the request is that redirect's hop.
/// Taken in the request's first poll, and nothing is put back: of two
/// concurrent requests to one destination, the first takes the hop.
pub(super) fn take_hop(hops: &Mutex<VecDeque<Hop>>, canonical: &str) -> Option<Pin> {
    let mut hops = hops.lock().expect("the run's redirects");
    hops.iter()
        .position(|(url, _)| url.as_str() == canonical)
        .and_then(|at| hops.remove(at))
        .map(|(_, from)| from)
}

// CYFR's pin of a pinned request, a redirect's hop from the pin it came
// from; or its refusal. A pin naming another origin than the URL's, or a
// hop's pin on another origin than its `from`'s, is the runner's own.
async fn pinned(
    run: &Run,
    asked: &Asked,
    ask_no: u64,
    from: Option<Pin>,
    ticket: &Ticket,
) -> wasmtime::Result<Result<Pin, Refusal>> {
    let mut members = vec![
        ("ask_no", Value::from(ask_no)),
        ("url", Value::String((*asked.url).clone())),
    ];
    match &from {
        Some(from) => {
            members.push(("purpose", Value::String("redirect".to_owned())));
            members.push(("from", Value::String(from.id.clone())));
        }
        None => members.push(("purpose", Value::String(PURPOSE.to_owned()))),
    }
    let (outcome, _opening) =
        guarded(&run.host, "egress_pin", &args(members), ask_no, ticket).await?;
    let host = &asked.host;
    let pin = match outcome {
        Outcome::Answered(Reading::Ok(pin)) => match read_pin(pin.value()) {
            Some(pin) => pin,
            None => return Ok(Err(refusal(Kind::DnsError, words::PIN_NOT_CURRENT))),
        },
        Outcome::Answered(Reading::Refused(why) | Reading::Line { refusal: why, .. }) => {
            return Ok(Err(pin_refusal(why, host)));
        }
        _ => return Ok(Err(pin_refusal("lost", host))),
    };
    if !pin.origin.same(&asked.origin) {
        return Ok(Err(refusal(Kind::DnsError, words::pin_elsewhere(host))));
    }
    if let Some(from) = &from
        && !from.origin.same(&pin.origin)
    {
        return Ok(Err(refusal(
            Kind::RedirectCredentials,
            words::redirect_refused(host),
        )));
    }
    Ok(Ok(pin))
}

/// How a pin that was not granted, for `why`, answers a guest's request to
/// `host`: CYFR's refusals as recorded already, the person's no among them,
/// and the runner's own reasons (`unavailable`, `lost`, `elsewhere`,
/// `expired`) as its own. A number CYFR would not take again (`asked` at
/// the service's recheck, `spent`, `call_mismatch`) leaves no pin current.
pub fn pin_refusal(why: &str, host: &str) -> Refusal {
    match why {
        "domain" => cyfr(Kind::DomainBlocked.name(), words::pin_domain(host)),
        "denied" => cyfr(Kind::PrivateIpBlocked.name(), words::pin_denied(host)),
        "metadata" => cyfr(Kind::PrivateIpBlocked.name(), words::pin_metadata(host)),
        "resolution" => cyfr(Kind::DnsError.name(), words::pin_resolution(host)),
        "redirect_credentials" => cyfr(
            Kind::RedirectCredentials.name(),
            words::redirect_refused(host),
        ),
        "malformed" => cyfr(Kind::InvalidRequest.name(), words::BAD_URL),
        "line_denied" => cyfr(Kind::LineDenied.name(), words::LINE_DENIED),
        "elsewhere" => refusal(Kind::DnsError, words::pin_elsewhere(host)),
        "expired" => refusal(Kind::DnsError, words::pin_expired(host)),
        "unavailable" => refusal(Kind::DnsError, words::pin_unavailable(host)),
        _lost => refusal(Kind::DnsError, words::PIN_NOT_CURRENT),
    }
}

/// A pin as `Prima.PinnedTarget.read/1` reads one: exactly its eight
/// members, an id of 1 to 128 base64url characters, an IP literal and the
/// family that matches it, an `http` or `https` scheme, a port of 1 to
/// 65535, a hostname or bracketed IPv6 literal, an expiry of 0 to
/// 2^53 − 1, and the number of the call it pins, 1 to 2^53 − 1; its id and
/// origin. None for anything else.
pub fn read_pin(pin: &Value) -> Option<Pin> {
    let pin = pin.as_object()?;
    let members = [
        "id",
        "ip",
        "family",
        "scheme",
        "port",
        "host",
        "expires_at",
        "ask_no",
    ];
    if pin.len() != members.len() || !members.iter().all(|member| pin.contains_key(*member)) {
        return None;
    }
    let id = pin.get("id")?.as_str()?;
    let valid_id = (1..=128).contains(&id.len())
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-');
    let family = ip_family(pin.get("ip")?.as_str()?)?;
    let family_matches =
        crate::wire::bounded(pin.get("family")?, 4..=6).ok() == Some(u64::from(family));
    let scheme = pin.get("scheme")?.as_str()?;
    let port = crate::wire::bounded(pin.get("port")?, 1..=65_535).ok()?;
    let expires = crate::wire::bounded(pin.get("expires_at")?, 0..=crate::wire::MAX_INTEGER);
    let ask_no = crate::wire::bounded(pin.get("ask_no")?, 1..=crate::wire::MAX_INTEGER);
    let host = pin.get("host")?.as_str()?;
    if !valid_id
        || !family_matches
        || !matches!(scheme, "http" | "https")
        || expires.is_err()
        || ask_no.is_err()
        || !valid_host(host)
    {
        return None;
    }
    let host = host
        .strip_prefix('[')
        .and_then(|inner| inner.strip_suffix(']'))
        .unwrap_or(host);
    Some(Pin {
        id: id.to_owned(),
        origin: Origin {
            scheme: scheme.to_owned(),
            host: host.to_ascii_lowercase(),
            port: u16::try_from(port).ok()?,
        },
    })
}

/// The family of an IP literal as `Prima.PinnedTarget` reads one, which is
/// Erlang's `inet:parse_strict_address/1` with no sign in the address (Rust's
/// parsers take none either): a dotted quad of four decimal octets
/// without leading zeros, or an IPv6 address. An IPv6 address may carry a
/// zone after its first `%` only when its first group is `fe80` or `ff02`,
/// its second group is 0, and it embeds no IPv4 address; a zone that
/// begins with `0` is a decimal number up to 65535, and any other zone is
/// any text. None for anything else.
pub fn ip_family(ip: &str) -> Option<u8> {
    if let Ok(address) = ip.parse::<std::net::IpAddr>() {
        return Some(if address.is_ipv4() { 4 } else { 6 });
    }
    let (address, zone) = ip.split_once('%')?;
    let segments = address.parse::<std::net::Ipv6Addr>().ok()?.segments();
    let scoped = matches!(segments[0], 0xfe80 | 0xff02) && segments[1] == 0;
    let zone_read = !zone.starts_with('0')
        || (zone.bytes().all(|b| b.is_ascii_digit())
            && zone.parse::<u32>().is_ok_and(|n| n <= 65_535));
    (scoped && zone_read && !address.contains('.')).then_some(6)
}

// A pin's host: an IPv6 address in brackets (`ip_family`), or a hostname of labels of
// letters, digits, `_` and `-`, none starting or ending with `-`, at most
// 63 characters each and 253 in all, with an optional final dot.
fn valid_host(host: &str) -> bool {
    // A bracketed host is the address the pin's `ip` would be, read by
    // the same reader; its first `]` is its last character, so a zone,
    // which is any text, takes no bracket in.
    if let Some(inner) = host.strip_prefix('[') {
        return inner
            .strip_suffix(']')
            .is_some_and(|inner| !inner.contains(']') && ip_family(inner) == Some(6));
    }
    let label = |label: &str| {
        let bytes = label.as_bytes();
        (1..=63).contains(&bytes.len())
            && bytes
                .iter()
                .all(|b| b.is_ascii_alphanumeric() || *b == b'_' || *b == b'-')
            && bytes[0] != b'-'
            && bytes[bytes.len() - 1] != b'-'
    };
    (1..=253).contains(&host.len()) && host.strip_suffix('.').unwrap_or(host).split('.').all(label)
}

// The attached fetch of `asked` under its number `ask_no`, built as
// `Prima.AttachedRequest` builds one and read back as CYFR reads it
// (`Prima.AttachedRequest.read/1`), so the runner refuses what CYFR would;
// and its call id, fresh for each post. The frame holds a copy of the
// guest's headers and body, which `asked` keeps for a repeat after `asked`.
fn attached(
    attempt: &str,
    asked: &Asked,
    ask_no: u64,
    connection: &str,
) -> Result<(Outgoing, String), Refusal> {
    let unread = || refusal(Kind::InvalidRequest, words::ATTACHED_UNREAD);
    let connection_valid = {
        let bytes = connection.as_bytes();
        (1..=32).contains(&bytes.len())
            && bytes[0].is_ascii_lowercase()
            && bytes[1..]
                .iter()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || *b == b'_' || *b == b'-')
    };
    let url_valid = asked.url.len() <= crate::relay::MAX_URL_BYTES
        && crate::wire::is_text(&asked.url)
        && Url::parse(&asked.url).is_some_and(|url| url.admissible());
    if !connection_valid || !url_valid {
        return Err(unread());
    }
    let headers = &asked.headers.0;
    let shaped = headers.len() <= crate::relay::MAX_HEADERS
        && headers.iter().all(|(name, value)| {
            name.len() <= crate::relay::MAX_HEADER_NAME_BYTES
                && !name.is_empty()
                && name
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"!#$%&'*+-.^_`|~".contains(&b))
                && value.len() <= crate::relay::MAX_HEADER_VALUE_BYTES
                && !value.chars().any(|c| c.is_ascii_control() && c != '\t')
        });
    if !shaped {
        return Err(unread());
    }
    if headers
        .iter()
        .any(|(name, _)| CREDENTIAL_HEADERS.contains(&name.to_ascii_lowercase().as_str()))
    {
        return Err(refusal(
            Kind::CredentialHeaderRefused,
            words::CREDENTIAL_HEADER,
        ));
    }
    if let Some((name, _)) = headers.iter().find(|(name, _)| framing(name)) {
        return Err(refusal(Kind::InvalidRequest, words::attached_header(name)));
    }
    let mut bytes = [0u8; 16];
    getrandom::fill(&mut bytes).expect("the operating system's random source answers");
    let call_id = encode_base64url(&bytes);
    // The service posts the request to CYFR as one `attached_fetch` call:
    // a body whose call would seal past a host call's bound is refused
    // here, whatever the node's `max_request_size` says.
    if crate::host::sealed_len(
        "attached_fetch",
        &attached_args(asked, ask_no, connection, &call_id),
    ) > crate::host::MAX_BODY_BYTES
    {
        return Err(refusal(Kind::RequestTooLarge, words::ATTACHED_TOO_LARGE));
    }
    let frame = Outgoing::AttachedFetch {
        attempt: attempt.to_owned(),
        call_id: call_id.clone(),
        ask_no,
        connection: connection.to_owned(),
        purpose: PURPOSE.to_owned(),
        method: asked.method.clone(),
        url: (*asked.url).clone(),
        headers: asked.headers.0.clone(),
        body: asked.body.to_vec(),
    };
    Ok((frame, call_id))
}

/// The args the service posts an attached request to CYFR with, as
/// `Prima.AttachedRequest.to_args/1` writes them, for their size alone:
/// the body's base64 text is measured, never written.
fn attached_args(
    asked: &Asked,
    ask_no: u64,
    connection: &str,
    call_id: &str,
) -> serde_json::Map<String, Value> {
    let headers = asked
        .headers
        .0
        .iter()
        .map(|(name, value)| {
            Value::Array(vec![
                Value::String(name.clone()),
                Value::String(value.clone()),
            ])
        })
        .collect();
    let mut members = vec![
        ("ask_no", Value::from(ask_no)),
        ("call_id", Value::String(call_id.to_owned())),
        ("connection", Value::String(connection.to_owned())),
        ("headers", Value::Array(headers)),
        ("method", Value::String(asked.method.clone())),
        ("purpose", Value::String(PURPOSE.to_owned())),
        ("url", Value::String((*asked.url).clone())),
    ];
    if !asked.body.is_empty() {
        // A placeholder of the base64 text's length stands for the body.
        let encoded = asked.body.len().div_ceil(3) * 4;
        members.push(("body", Value::String("A".repeat(encoded))));
        members.push(("body_encoding", Value::String("base64".to_owned())));
    }
    args(members)
}

/// Whether `name` is a header that frames or routes a request, or
/// overrides its method or target (`Prima.Network.framing_or_override_header?/1`).
pub fn framing(name: &str) -> bool {
    let name = name.to_ascii_lowercase();
    FRAMING_HEADERS.contains(&name.as_str())
        || OVERRIDE_HEADERS.contains(&name.as_str())
        || OVERRIDE_PREFIXES
            .iter()
            .any(|prefix| name.starts_with(prefix))
}

// ============================================================================
// How a fetch ends, as its guest is told
// ============================================================================

/// How a fetch the relay ended early with `code` answers a guest's request
/// to `host` (`Prima.RunnerRelay.fetch_end_codes/0`): a pin code of the
/// roster as that refused pin does; any other code the relay names as its
/// rule; and a code it does not name, a `pin_` code off the roster among
/// them, as the transport's failure that code names.
pub fn ended_with(code: &str, host: &str, limits: &Limits) -> Refusal {
    if let Some(why) = code.strip_prefix("pin_")
        && PIN_WHYS.contains(&why)
    {
        return pin_refusal(why, host);
    }
    let timeout = limits.timeout_ms();
    match code {
        "timeout" => refusal(Kind::Timeout, words::request_timeout(timeout)),
        "connect_timeout" => refusal(
            Kind::Timeout,
            words::connect_timeout(CONNECT_TIMEOUT_MS.min(timeout)),
        ),
        "rate_limited" => refusal(Kind::RateLimited, words::RATE_LIMITED),
        "response_too_large" => refusal(
            Kind::ResponseTooLarge,
            words::response_too_large(limits.max_response_size),
        ),
        "request_too_large" => refusal(Kind::RequestTooLarge, words::SERVICE_SIZE),
        "method_blocked" => refusal(Kind::MethodBlocked, words::SERVICE_METHOD),
        "scheme_blocked" => refusal(Kind::SchemeBlocked, words::SERVICE_SCHEME),
        "domain_blocked" => refusal(Kind::DomainBlocked, words::service_domain(host)),
        "invalid_request" => refusal(Kind::InvalidRequest, words::SERVICE_HEADER),
        "private_ip_blocked" => refusal(Kind::PrivateIpBlocked, words::SERVICE_METADATA),
        "lost" | "uncertain" | "http_error" | "bad_frame" | "fetch_failed" | "refused" => {
            refusal(Kind::HttpError, words::HTTP_FAILED)
        }
        code => refusal(Kind::HttpError, words::http_failed(code)),
    }
}

/// How a fetch's `end` answers a guest's request to `host`, a fetch whole
/// answering nothing. An attached answer lost or never reaching its
/// service leaves the relay in doubt, which is what keeps its runner from
/// reuse (`crate::relay::Relay::idle`), whoever reads it.
pub fn ended_as(end: &Ended, host: &str, limits: &Limits) -> Option<Refusal> {
    match end {
        Ended::Whole => None,
        Ended::Code(code) => Some(ended_with(code, host, limits)),
        Ended::Refused { kind, message } | Ended::Failed { kind, message } => {
            Some(cyfr(kind, message.as_str()))
        }
        Ended::LineDenied => Some(cyfr(Kind::LineDenied.name(), words::LINE_DENIED)),
        Ended::Asked | Ended::Lost | Ended::Unread => {
            Some(refusal(Kind::HttpError, words::HTTP_FAILED))
        }
        Ended::Closed => Some(refusal(Kind::HttpError, words::http_failed("relay_closed"))),
    }
}

/// The codes the relay ends a fetch with when it refused the request
/// before it connected, by its rule (`Prima.RunnerRelay.fetch_end_codes/0`).
pub const UNSENT_CODES: [&str; 7] = [
    "rate_limited",
    "method_blocked",
    "scheme_blocked",
    "domain_blocked",
    "invalid_request",
    "request_too_large",
    "private_ip_blocked",
];

/// Whether a fetch that ended with `end` before its head was refused
/// before anything was done: CYFR refused the attached request, or the
/// relay refused the request before it connected, by its rule
/// (`UNSENT_CODES`) or by its pin, which CYFR or the service refused at
/// the service's own ask. Any other end was of a request done or begun.
/// Such an end is `cyfr:host/types.error`'s `refused` unless CYFR found no
/// address for the host, which fails (`Refusal::answered`).
pub fn nothing_done(end: &Ended) -> bool {
    match end {
        Ended::Refused { .. } | Ended::Asked | Ended::LineDenied => true,
        Ended::Code(code) => {
            UNSENT_CODES.contains(&code.as_str())
                || code
                    .strip_prefix("pin_")
                    .is_some_and(|why| PIN_WHYS.contains(&why))
        }
        _ => false,
    }
}

// ============================================================================
// The import
// ============================================================================

impl http::Host for Guest {}

impl<U: Send + 'static> http::HostWithStore<U> for HasSelf<Guest> {
    async fn send(
        accessor: &Accessor<U, Self>,
        request: Request,
    ) -> wasmtime::Result<Result<Response, Error>> {
        let run = run_of(accessor);
        let started = Instant::now();
        let lifted = lifted_bytes(&request);
        // The first poll: the request's number, the request read against
        // its room, its permits and its argument's room, and its redirect
        // entry.
        let ask_no = run.ask_no();
        let mut asked = match requested(request, &run.limits) {
            Ok(asked) => asked,
            Err(refused) => return Ok(Err(answer(&run, refused, None).await?)),
        };
        let ticket = match run.ticket(true, budget::fetch_room(lifted)) {
            Ok(ticket) => ticket,
            Err(refusal) => return Ok(Err(refusal)),
        };
        let mut from = match asked.connection {
            None => take_hop(&run.hops, &asked.canonical),
            Some(_) => None,
        };
        if let Err(refusal) = ticket.admit(budget::FETCH_ANSWER_BYTES).await {
            return Ok(Err(refusal));
        }
        // An attached request CYFR refuses `asked` is sent again under its
        // number once its question is decided; a pinned one waits in its
        // pin's call.
        let (sent, ending, reading, (status, mut headers)) = loop {
            let mut sent = match send(&run, &mut asked, ask_no, from.take(), &ticket).await? {
                Ok(sent) => sent,
                Err(refused) => return Ok(Err(answer(&run, refused, Some(&ticket)).await?)),
            };
            let ending = Ending::new();
            let reading = BodyRead(ending.clone());
            Watcher::start(
                &run,
                &sent,
                EventFields::of(&run, &asked, started),
                &asked.host,
                ticket.clone(),
                ending.clone(),
            );
            match head(&run, &asked, &mut sent.fetch).await {
                Ok(head) => break (sent, ending, reading, head),
                // An end the relay gave is recorded by the watcher; the
                // guest is answered alone.
                Err(Headless::Ended(error)) => return Ok(Err(error)),
                Err(Headless::Asked) => {
                    drop((sent, reading));
                    if super::ask::waited(&run.host, ask_no, &ticket)
                        .await?
                        .is_some()
                    {
                        let unasked = refusal(Kind::HttpError, words::HTTP_FAILED);
                        return Ok(Err(unasked.answered(true)));
                    }
                }
            }
        };
        if let Some(pin) = &sent.pin {
            redirected(&run.hops, &asked, pin, status, &headers.0);
        }
        // The head goes to the guest with this answer: what the fetch
        // holds from here is its inbox.
        ticket.room.shrink_to(crate::relay::INITIAL_CREDIT);
        let end = end_of(
            sent.fetch.watch(),
            ending.clone(),
            asked.host.clone(),
            run.limits.clone(),
        );
        let body = Body {
            fetch: Some(sent.fetch),
            waiting: None,
            read: 0,
            max: run.limits.max_response_size,
            ending,
            _reading: reading,
        };
        let headers = std::mem::take(&mut headers.0);
        accessor.with(|mut access| {
            let body = StreamReader::new(&mut access, body)?;
            let end = FutureReader::new(&mut access, end)?;
            Ok(Ok(Response {
                status,
                headers,
                body,
                end,
            }))
        })
    }
}

/// Why a fetch's answer has no head: CYFR refused its attached request
/// `asked`, or it ended so, as its guest is answered.
enum Headless {
    Asked,
    Ended(Error),
}

/// The head of `fetch`'s answer, waited for at most the node's timeout and
/// the relay's grace: its status and headers, or how it ended without one,
/// refused when nothing was done (`nothing_done`) and failed otherwise, a
/// host CYFR found no address for failing too (`Refusal::answered`).
/// No body arrives before its head.
async fn head(run: &Run, asked: &Asked, fetch: &mut Fetch) -> Result<(u16, Headers), Headless> {
    let wait = Duration::from_millis(run.limits.timeout_ms()) + RELAY_GRACE;
    match fetch.next(1, wait).await {
        None => Err(Headless::Ended(super::failed(
            Kind::Timeout.name(),
            words::request_timeout(run.limits.timeout_ms()),
        ))),
        Some(Taken::Head { status, headers }) => Ok((status, headers)),
        Some(Taken::Body(_)) => Err(Headless::Ended(super::failed(
            Kind::HttpError.name(),
            words::HTTP_FAILED,
        ))),
        Some(Taken::End(Ended::Asked)) => Err(Headless::Asked),
        Some(Taken::End(end)) => {
            let ended = ended_as(&end, &asked.host, &run.limits)
                .unwrap_or_else(|| refusal(Kind::HttpError, words::HTTP_FAILED));
            Err(Headless::Ended(ended.answered(nothing_done(&end))))
        }
    }
}

/// What a body's reading came to beside the relay's own end: whether it
/// ended past the node's `max_response_size`, and whether its reading is
/// over (`BodyRead`), each change seen by its watchers.
struct Ending {
    refused: Mutex<Option<Refusal>>,
    done: AtomicBool,
    changed: tokio::sync::watch::Sender<u64>,
}

impl Ending {
    fn new() -> Arc<Ending> {
        Arc::new(Ending {
            refused: Mutex::new(None),
            done: AtomicBool::new(false),
            changed: tokio::sync::watch::channel(0).0,
        })
    }

    fn refuse(&self, refused: Refusal) {
        *self.refused.lock().expect("a body's end") = Some(refused);
        self.changed.send_modify(|count| *count += 1);
    }

    fn refused(&self) -> Option<Refusal> {
        self.refused.lock().expect("a body's end").clone()
    }
}

/// A body's reading, over once this is dropped: held by the import until it
/// hands the body to its guest, then by the body, so a request whose
/// import ends early, or whose body the guest drops or reads to its end,
/// ends its reading. The watcher records the fetch only then, a refusal of
/// the body's own size among what it records.
struct BodyRead(Arc<Ending>);

impl Drop for BodyRead {
    fn drop(&mut self) {
        self.0.done.store(true, Ordering::SeqCst);
        self.0.changed.send_modify(|count| *count += 1);
    }
}

/// How a body ended, as its `end` future answers: whole, or why not.
async fn end_of(
    mut watch: Watch,
    ending: Arc<Ending>,
    host: String,
    limits: Limits,
) -> wasmtime::Result<Result<(), Error>> {
    let mut changes = ending.changed.subscribe();
    loop {
        if let Some(refused) = ending.refused() {
            return Ok(Err(super::failed(&refused.kind, refused.message)));
        }
        if let (_, Some(end)) = watch.now() {
            return Ok(match ended_as(&end, &host, &limits) {
                None => Ok(()),
                Some(refused) => Err(super::failed(&refused.kind, refused.message)),
            });
        }
        tokio::select! {
            () = watch.changed() => {}
            _ = changes.changed() => {}
        }
    }
}

/// A body as the guest reads it: each read takes at most what the read
/// asks for from the relay's inbox, which grants it back as credit.
/// Dropped, its fetch drains in the relay.
struct Body {
    fetch: Option<Fetch>,
    /// The wait for the inbox to change, while no piece is there.
    waiting: Option<Pinned<Box<dyn std::future::Future<Output = ()> + Send>>>,
    read: u64,
    max: u64,
    ending: Arc<Ending>,
    _reading: BodyRead,
}

impl<D> StreamProducer<D> for Body {
    type Item = u8;
    type Buffer = Option<u8>;

    fn poll_produce<'a>(
        self: Pinned<&mut Self>,
        cx: &mut Context<'_>,
        mut store: StoreContextMut<'a, D>,
        destination: Destination<'a, u8, Option<u8>>,
        finish: bool,
    ) -> Poll<wasmtime::Result<StreamResult>> {
        let this = self.get_mut();
        loop {
            let Some(fetch) = this.fetch.as_mut() else {
                return Poll::Ready(Ok(StreamResult::Dropped));
            };
            let capacity = destination.remaining(&mut store)?.unwrap_or(0);
            if capacity == 0 {
                return Poll::Ready(Ok(StreamResult::Completed));
            }
            // Watched before the take, so a piece that arrives after it
            // wakes the wait.
            let mut changes = fetch.changes();
            changes.borrow_and_update();
            match fetch.try_next(capacity) {
                Some(Taken::Body(piece)) => {
                    this.read += piece.len() as u64;
                    if this.read > this.max {
                        this.ending.refuse(refusal(
                            Kind::ResponseTooLarge,
                            words::response_counted(this.read, this.max),
                        ));
                        this.fetch = None;
                        return Poll::Ready(Ok(StreamResult::Dropped));
                    }
                    let mut direct = destination.as_direct(store, piece.len());
                    let room = direct.remaining()?;
                    let written = room.len().min(piece.len());
                    room[..written].copy_from_slice(&piece[..written]);
                    direct.mark_written(written);
                    return Poll::Ready(Ok(StreamResult::Completed));
                }
                Some(Taken::End(_)) => {
                    this.fetch = None;
                    return Poll::Ready(Ok(StreamResult::Dropped));
                }
                Some(Taken::Head { .. }) => {}
                None if finish => return Poll::Ready(Ok(StreamResult::Cancelled)),
                None => {
                    let mut wait: Pinned<Box<dyn std::future::Future<Output = ()> + Send>> =
                        Box::pin(async move {
                            let _ = changes.changed().await;
                        });
                    match wait.as_mut().poll(cx) {
                        Poll::Ready(()) => {}
                        Poll::Pending => {
                            this.waiting = Some(wait);
                            return Poll::Pending;
                        }
                    }
                }
            }
        }
    }
}

// A redirecting answer's next hop, from the pin it came from: where its
// `Location` points, resolved against the request's URL. The run keeps its
// latest `MAX_HOPS`, the oldest forgotten first.
fn redirected(
    hops: &Mutex<VecDeque<Hop>>,
    asked: &Asked,
    pin: &Pin,
    status: u16,
    headers: &[Header],
) {
    if !matches!(status, 301 | 302 | 303 | 307 | 308) {
        return;
    }
    let Some((_, location)) = headers
        .iter()
        .find(|(name, _)| name.eq_ignore_ascii_case("location"))
    else {
        return;
    };
    let (Some(base), Some(reference)) = (Url::parse(&asked.url), Url::parse(location)) else {
        return;
    };
    let next = base.merge(&reference);
    if !next.admissible() {
        return;
    }
    let canonical = next.canonical();
    let mut hops = hops.lock().expect("the run's redirects");
    hops.retain(|(url, _)| *url != canonical);
    hops.truncate(MAX_HOPS - 1);
    hops.push_front((canonical, pin.clone()));
}

/// The guest's answer to `refused`, which the runner reports to CYFR when
/// it is one CYFR records and did not decide itself: under the request's
/// own `ticket` once it holds one, else under a ticket of its own, which a
/// run at its posts goes without, the report with it. It is made before
/// the request was sent, so nothing was done: refused, unless CYFR found
/// no address for the host.
async fn answer(run: &Run, refused: Refusal, ticket: Option<&Ticket>) -> wasmtime::Result<Error> {
    if refused.recorded() {
        let own;
        let ticket = match ticket {
            Some(ticket) => Some(ticket),
            None => {
                own = run.ticket(false, budget::call_room(0, 1024)).ok();
                own.as_ref()
            }
        };
        if let Some(ticket) = ticket {
            record(&run.host, &refused, ticket).await?;
        }
    }
    Ok(refused.answered(true))
}

/// Report `refused` to CYFR for its record under `ticket`, when CYFR
/// records it and did not decide it itself.
pub(super) async fn record(
    host: &crate::attempt::Host,
    refused: &Refusal,
    ticket: &Ticket,
) -> wasmtime::Result<()> {
    if !refused.recorded() {
        return Ok(());
    }
    let (outcome, _opening) = host
        .post(
            "record_denial",
            args([
                ("type", Value::String(refused.kind.clone())),
                ("message", Value::String(refused.message.clone())),
            ]),
            ticket,
        )
        .await;
    ended("record_denial", &outcome)
}

/// What a fetch's answer means for its attempt, recorded once each as it
/// arrives, whoever reads it: its `http.request` event when its head
/// arrives, or with `error` when it ends with none, and the relay's
/// refusal reported to CYFR under the request's ticket. The watcher holds
/// its attempt's host weakly: once the attempt is gone there is nothing to
/// record for it.
pub struct Watcher {
    settling: tokio::sync::Mutex<()>,
    evented: AtomicBool,
    settled: AtomicBool,
    fields: EventFields,
    host: String,
    limits: Limits,
    watch: Watch,
    /// How its body ended before the relay's own end, when it did: past the
    /// node's `max_response_size`, which the runner reports as its own.
    ending: Arc<Ending>,
    /// The request's permits and room, for the report it makes: let go
    /// once everything of the fetch is recorded, so a fetch that ended
    /// holds none of its run's posts while its attempt runs on.
    ticket: Mutex<Option<Ticket>>,
}

impl Watcher {
    /// Watch `sent`'s answer for its attempt, `run`, from now until its
    /// end, beside its guest's reads.
    fn start(
        run: &Run,
        sent: &Sent,
        fields: EventFields,
        host: &str,
        ticket: Ticket,
        ending: Arc<Ending>,
    ) {
        let watcher = Arc::new(Watcher {
            settling: tokio::sync::Mutex::new(()),
            evented: AtomicBool::new(false),
            settled: AtomicBool::new(false),
            fields,
            host: host.to_owned(),
            limits: run.limits.clone(),
            watch: sent.fetch.watch(),
            ending,
            ticket: Mutex::new(Some(ticket)),
        });
        run.host.watch(watcher.clone());
        let attempt = Arc::downgrade(&run.host);
        let mut changed = sent.fetch.watch();
        let mut reading = watcher.ending.changed.subscribe();
        tokio::spawn(async move {
            loop {
                let Some(host) = Weak::upgrade(&attempt) else {
                    return;
                };
                if watcher.settle(&host).await {
                    return;
                }
                drop(host);
                tokio::select! {
                    () = changed.changed() => {}
                    _ = reading.changed() => {}
                }
            }
        });
    }

    /// Record what has arrived and is not yet recorded, once; whether the
    /// fetch has ended and everything of it is recorded. One settling at a
    /// time: a caller waits for one already under way, its event sent and
    /// its report answered or failed, so the attempt that settles its
    /// fetches before it closes waits for what its watchers are reporting.
    pub async fn settle(&self, host: &crate::attempt::Host) -> bool {
        let _settling = self.settling.lock().await;
        let (status, end) = self.watch.now();
        if let Some(status) = status
            && !self.evented.swap(true, Ordering::SeqCst)
        {
            self.fields
                .send(host, Meta::Integer(u64::from(status)))
                .await;
        }
        // The fetch is recorded once its end has come and its body's
        // reading is over, which may still end it past its size.
        let Some(end) = end else {
            return false;
        };
        if !self.ending.done.load(Ordering::SeqCst) {
            return false;
        }
        if self.settled.load(Ordering::SeqCst) {
            return true;
        }
        // A request CYFR refused `asked` is sent again: its repeat is the
        // request, and this try records nothing.
        if end == Ended::Asked {
            drop(self.ticket.lock().expect("a watcher's ticket").take());
            self.settled.store(true, Ordering::SeqCst);
            return true;
        }
        // The body's own end, past its size, is the runner's refusal to
        // report; the relay's end after it is its draining.
        let refused = self
            .ending
            .refused()
            .or_else(|| ended_as(&end, &self.host, &self.limits));
        if !self.evented.swap(true, Ordering::SeqCst) {
            self.fields.send(host, Meta::text("error")).await;
        }
        let ticket = self.ticket.lock().expect("a watcher's ticket").take();
        if let (Some(refused), Some(ticket)) = (refused, &ticket) {
            // A report whose answer is too deep ends nothing here: the
            // attempt's own calls meet the same answer.
            let _ = record(host, &refused, ticket).await;
        }
        drop(ticket);
        // Settled once everything of it is recorded, not when it began.
        self.settled.store(true, Ordering::SeqCst);
        true
    }

    /// Whether everything of the fetch is recorded.
    pub fn settled(&self) -> bool {
        self.settled.load(Ordering::SeqCst)
    }
}

/// What a request's `http.request` event names, beside its status: its
/// entry, method and the host it asked for, and when it began.
#[derive(Clone)]
pub struct EventFields {
    entry_ref: String,
    method: String,
    hostname: String,
    started: Instant,
}

impl EventFields {
    pub(super) fn of(run: &Run, asked: &Asked, started: Instant) -> EventFields {
        EventFields {
            entry_ref: run.entry_ref.clone(),
            method: asked.method.clone(),
            hostname: asked.host.clone(),
            started,
        }
    }

    /// Send the event with `status`, an HTTP status or why it has none; its
    /// `system_time` in microseconds since the epoch, as the roster takes it.
    pub async fn send(&self, host: &crate::attempt::Host, status: Meta) {
        let system_time = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |since| {
                u64::try_from(since.as_micros()).unwrap_or(u64::MAX)
            });
        host.event(Event {
            name: "http.request",
            measurements: vec![
                ("duration_ms", super::storage::elapsed_ms(self.started)),
                ("system_time", system_time),
            ],
            metadata: vec![
                ("entry_ref", Meta::text(&self.entry_ref)),
                ("method", Meta::text(&self.method)),
                ("hostname", Meta::text(&self.hostname)),
                ("status", status),
            ],
        })
        .await;
    }
}
