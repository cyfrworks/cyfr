// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Asking somebody outside something over HTTP, once: the account directory,
//! and the servers of its people's tools that take no credential. One that
//! takes one is asked by the teller. Nobody is followed to where they say.

use std::convert::Infallible;
use std::net::{IpAddr, SocketAddr};
use std::pin::Pin;
use std::sync::Arc;
use std::time::Duration;

use emissary::Dials;
use emissary::io::{Io, Whole};
use hyper::body::{Body as _, Bytes, Incoming};
use hyper::client::conn::http1;
use hyper::header::{ACCEPT_ENCODING, CONNECTION, HOST, HeaderName, HeaderValue};
use hyper::{HeaderMap, Method, Request, StatusCode, Uri};
use opus::{EgressPolicy, OutwardHttp, Unattached};
use prima::dest;
use prima::net::FRAMING_HEADERS;
use prima::task::BoxFuture;
use prima::{Class, Reason, Refusal};
use rustls::pki_types::pem::PemObject as _;
use rustls::pki_types::{CertificateDer, ServerName};
use rustls::{ClientConfig, RootCertStore};
use sanctum::{Addresses, Attached, Items, Source};
use tokio::net::{TcpStream, ToSocketAddrs, lookup_host};
use tokio::time::{Instant, timeout, timeout_at};
use tokio_rustls::TlsConnector;

use crate::listen::Connection;
use crate::opening::Stop;

/// The most a head of theirs spans.
const MAX_HEAD_BYTES: usize = 64 * 1024;
/// How long a connection may take to be made, where its answer may take
/// longer.
const CONNECTED_WITHIN: Duration = Duration::from_secs(10);

const ELSEWHERE: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("outward_address_refused"),
    "The server is at an address CYFR does not send to.",
);
const UNSENT: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("outward_unreachable"),
    "The server cannot be reached just now.",
);
const UNCERTAIN: Refusal = Refusal::new(
    Class::Uncertain,
    Reason::new("outward_uncertain"),
    "The request may or may not have been sent.",
);
const TOO_LONG: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("outward_answer_too_long"),
    "The server answered more than CYFR reads.",
);
const CUT: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("outward_answer_cut"),
    "The server's answer broke off.",
);

/// Who is taken for who they say they are: whoever the public authorities
/// vouch for, and `roots`, each as PEM, which the description has in its
/// member `of`.
pub(crate) fn trusts(of: &str, roots: &[String]) -> Result<TlsConnector, Stop> {
    let wrong = || Stop::Refused(format!("the description: {of} does not read"));
    let mut store = RootCertStore::empty();
    store.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
    for pem in roots {
        let before = store.len();
        for root in CertificateDer::pem_slice_iter(pem.as_bytes()) {
            let root = root.map_err(|_| wrong())?;
            store.add(root).map_err(|_| wrong())?;
        }
        if store.len() == before {
            return Err(wrong());
        }
    }
    let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
    let config = ClientConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .map_err(|why| Stop::Faulted(format!("no TLS: {why}")))?;
    let mut config = config.with_root_certificates(store).with_no_client_auth();
    config.alpn_protocols = vec![b"http/1.1".to_vec()];
    Ok(TlsConnector::from(Arc::new(config)))
}

/// Why there is no answer.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Unanswered {
    /// Nothing left.
    Unsent,
    /// Something may have.
    Lost,
}

/// A connection to `to`, and over TLS to whoever is known by `name`.
pub(crate) async fn dial(
    to: impl ToSocketAddrs,
    name: Option<(&TlsConnector, ServerName<'static>)>,
) -> Result<Connection, Unanswered> {
    let dials = async {
        let stream = TcpStream::connect(to).await?;
        stream.set_nodelay(true)?;
        Ok::<Connection, std::io::Error>(match name {
            None => Box::new(stream),
            Some((tls, name)) => Box::new(tls.connect(name, stream).await?),
        })
    };
    let dialed = timeout(CONNECTED_WITHIN, dials).await;
    let dialed = dialed.map_err(|_| Unanswered::Unsent)?;
    dialed.map_err(|_| Unanswered::Unsent)
}

/// What somebody answers, whose body comes as it is read.
pub(crate) struct Answer {
    pub(crate) status: StatusCode,
    headers: HeaderMap,
    body: Incoming,
    /// What the body comes by, for as long as it does.
    connection: BoxFuture<'static, Infallible>,
}

/// Asks for `url` over `stream`, which is used for nothing else.
pub(crate) async fn ask(
    stream: Connection,
    url: &Uri,
    mut request: Request<Whole>,
) -> Result<Answer, Unanswered> {
    let target = url.path_and_query().map_or("/", |it| it.as_str());
    let authority = url.authority().ok_or(Unanswered::Unsent)?;
    let host = HeaderValue::from_str(authority.as_str()).map_err(|_| Unanswered::Unsent)?;
    *request.uri_mut() = target.parse().map_err(|_| Unanswered::Unsent)?;
    request.headers_mut().insert(HOST, host);
    let close = HeaderValue::from_static("close");
    request.headers_mut().insert(CONNECTION, close);
    let mut speaks = http1::Builder::new();
    let speaks = speaks.max_buf_size(MAX_HEAD_BYTES).handshake(Io(stream));
    let (mut sender, connection) = speaks.await.map_err(|_| Unanswered::Unsent)?;
    // Whoever waits for something by it is told once it is over.
    let mut connection: BoxFuture<'static, Infallible> = Box::pin(async {
        drop(connection.await);
        std::future::pending().await
    });
    let response = tokio::select! {
        response = sender.send_request(request) => response,
        never = &mut connection => match never {},
    };
    let (head, body) = response.map_err(|_| Unanswered::Lost)?.into_parts();
    Ok(Answer {
        status: head.status,
        headers: head.headers,
        body,
        connection,
    })
}

impl Answer {
    /// The next bytes of its body, or none once it is whole.
    async fn next(&mut self) -> Option<Result<Bytes, Unanswered>> {
        loop {
            let body = &mut self.body;
            let frame = std::future::poll_fn(|cx| Pin::new(&mut *body).poll_frame(cx));
            let frame = tokio::select! {
                frame = frame => frame?,
                never = &mut self.connection => match never {},
            };
            match frame.map(hyper::body::Frame::into_data) {
                Ok(Ok(bytes)) => return Some(Ok(bytes)),
                // Trailers, which nobody here reads.
                Ok(Err(_)) => {}
                Err(_) => return Some(Err(Unanswered::Lost)),
            }
        }
    }

    /// The whole of its body, of at most `most` bytes.
    pub(crate) async fn whole(mut self, most: usize) -> Result<Vec<u8>, Unanswered> {
        let mut whole = Vec::new();
        while let Some(bytes) = self.next().await {
            let bytes = bytes?;
            if whole.len() + bytes.len() > most {
                return Err(Unanswered::Lost);
            }
            whole.extend_from_slice(&bytes);
        }
        Ok(whole)
    }
}

/// A body as whoever asked reads it, of so many bytes and until so long.
struct Bounded {
    of: Answer,
    left: u64,
    until: Instant,
    is_over: bool,
}

impl Items<Result<Vec<u8>, Refusal>> for Bounded {
    fn next(&mut self) -> BoxFuture<'_, Option<Result<Vec<u8>, Refusal>>> {
        Box::pin(async {
            if self.is_over {
                return None;
            }
            let next = timeout_at(self.until, self.of.next()).await;
            let next = match next.unwrap_or(Some(Err(Unanswered::Lost)))? {
                Err(_) => Err(CUT),
                Ok(bytes) => match self.left.checked_sub(bytes.len() as u64) {
                    None => Err(TOO_LONG),
                    Some(left) => {
                        self.left = left;
                        Ok(bytes.to_vec())
                    }
                },
            };
            self.is_over = next.is_err();
            Some(next)
        })
    }
}

const fn method(method: dest::Method) -> Method {
    match method {
        dest::Method::Get => Method::GET,
        dest::Method::Head => Method::HEAD,
        dest::Method::Post => Method::POST,
        dest::Method::Put => Method::PUT,
        dest::Method::Patch => Method::PATCH,
        dest::Method::Delete => Method::DELETE,
        dest::Method::Options => Method::OPTIONS,
    }
}

/// The name whoever is at `address` has to show, if `egress` lets `host` be
/// there, reached over TLS or not.
fn may_be_at(
    egress: &EgressPolicy,
    is_over_tls: bool,
    host: &str,
    address: IpAddr,
) -> Result<ServerName<'static>, Refusal> {
    let host = host.trim_start_matches('[').trim_end_matches(']');
    let may = egress.pick_server(is_over_tls, host, [address]) == Some(address);
    let name = ServerName::try_from(host.to_owned()).ok();
    name.filter(|_| may).ok_or(ELSEWHERE)
}

/// What sends the requests of its people that carry no credential. Whoever
/// answers one is vouched for by the public authorities and nobody else.
pub(crate) struct Outward {
    egress: EgressPolicy,
    tls: TlsConnector,
}

impl Outward {
    pub(crate) fn new(egress: EgressPolicy) -> Result<Self, Stop> {
        let tls = trusts("", &[])?;
        Ok(Self { egress, tls })
    }

    /// Fails unless `request` is to an address that the one rule lets a
    /// request to its host reach, whoever decided so before.
    fn reaches(&self, url: &Uri, request: &Unattached) -> Result<ServerName<'static>, Refusal> {
        may_be_at(
            &self.egress,
            url.scheme_str() == Some("https"),
            url.host().unwrap_or_default(),
            request.address.ip(),
        )
    }

    /// Sends `request` to `url`, whoever is at its address.
    async fn sends(
        &self,
        url: Uri,
        name: ServerName<'static>,
        request: Unattached,
    ) -> Result<Attached, Refusal> {
        let until = Instant::now() + Duration::from_millis(request.limits.timeout_ms);
        let mut asks = Request::new(Whole::from(Bytes::from(request.body)));
        *asks.method_mut() = method(request.head.method);
        for (name, value) in request.head.headers {
            let name = HeaderName::try_from(name).map_err(|_| UNSENT)?;
            let value = HeaderValue::try_from(value).map_err(|_| UNSENT)?;
            asks.headers_mut().append(name, value);
        }
        let plain = HeaderValue::from_static("identity");
        asks.headers_mut().insert(ACCEPT_ENCODING, plain);
        let tls = (url.scheme_str() == Some("https")).then_some((&self.tls, name));
        let stream = timeout_at(until, dial(request.address, tls)).await;
        let stream = stream.map_err(|_| UNSENT)?.map_err(|_| UNSENT)?;
        // From here it may be on its way.
        let answer = match timeout_at(until, ask(stream, &url, asks)).await {
            Ok(Ok(answer)) => answer,
            Ok(Err(Unanswered::Unsent)) => return Err(UNSENT),
            Ok(Err(Unanswered::Lost)) | Err(_) => return Err(UNCERTAIN),
        };
        let headers = answer.headers.iter();
        let headers = headers.filter(|(name, _)| !FRAMING_HEADERS.contains(&name.as_str()));
        let headers = headers.map(|(name, value)| {
            let value = String::from_utf8_lossy(value.as_bytes()).into_owned();
            (name.as_str().to_owned(), value)
        });
        Ok(Attached {
            status: answer.status.as_u16(),
            headers: headers.collect(),
            body: Source::new(Bounded {
                left: request.limits.response_bytes,
                of: answer,
                until,
                is_over: false,
            }),
        })
    }
}

/// By the machine's own lookup, and the home's one rule of where a request may
/// go.
impl Addresses for Outward {
    fn pin<'a>(&'a self, host: &'a str, port: u16) -> BoxFuture<'a, Result<SocketAddr, Refusal>> {
        Box::pin(async move {
            let found = timeout(CONNECTED_WITHIN, lookup_host((host, port))).await;
            let found = found.map_err(|_| UNSENT)?.map_err(|_| UNSENT)?;
            let address = self.egress.pick(host, found.map(|at| at.ip()));
            Ok(SocketAddr::new(address.ok_or(ELSEWHERE)?, port))
        })
    }
}

/// Below which name a chat platform makes an address for one socket: Slack
/// does. Discord's take a token, and are the teller's to dial.
const SOCKETS_BELOW: &str = ".slack.com";

/// Whether a chat's socket goes to `port` of `host` at all.
fn takes_sockets(host: &str, port: u16) -> bool {
    port == 443 && host.ends_with(SOCKETS_BELOW)
}

/// What dials for a chat's socket alone, whose address is all there is to
/// say. Whatever its bridge was told, it goes to that platform over TLS at its
/// own port, where the one rule lets it, or nowhere. Whom it trusts beside the
/// public authorities is its own: nothing else the home sends goes by that.
pub(crate) struct Sockets {
    egress: EgressPolicy,
    tls: TlsConnector,
}

impl Sockets {
    /// `roots` are who may vouch for the platform too, each as PEM.
    pub(crate) fn new(egress: EgressPolicy, roots: &[String]) -> Result<Self, Stop> {
        let tls = trusts("chat_socket_roots", roots)?;
        Ok(Self { egress, tls })
    }

    /// The name whoever is at `address` has to show, if a socket to `host`
    /// goes there at all.
    fn reaches(&self, host: &str, address: SocketAddr) -> Result<ServerName<'static>, Refusal> {
        if !takes_sockets(host, address.port()) {
            return Err(ELSEWHERE);
        }
        may_be_at(&self.egress, true, host, address.ip())
    }

    /// A connection to `address`, once whoever is there showed that they are
    /// `name`.
    async fn connects(
        &self,
        name: ServerName<'static>,
        address: SocketAddr,
    ) -> Result<Connection, Refusal> {
        let dialed = dial(address, Some((&self.tls, name))).await;
        dialed.map_err(|_| UNSENT)
    }
}

impl Dials for Sockets {
    fn dial<'a>(
        &'a self,
        host: &'a str,
        address: SocketAddr,
    ) -> BoxFuture<'a, Result<Connection, Refusal>> {
        Box::pin(async move {
            let name = self.reaches(host, address)?;
            self.connects(name, address).await
        })
    }
}

impl OutwardHttp for Outward {
    fn send(&self, request: Unattached) -> BoxFuture<'_, Result<Attached, Refusal>> {
        Box::pin(async move {
            let url: Uri = request.head.url.parse().map_err(|_| ELSEWHERE)?;
            let name = self.reaches(&url, &request)?;
            self.sends(url, name, request).await
        })
    }
}

#[cfg(test)]
#[path = "../tests/unit/outward.rs"]
mod tests;
