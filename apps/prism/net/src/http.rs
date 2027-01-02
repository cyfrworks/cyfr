// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The way to one home, or to the account service, and requests by it over
//! HTTP. Nobody is followed to where they say, and nothing is read past a
//! bound.

use std::convert::Infallible;
use std::io;
use std::pin::Pin;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::task::{Context, Poll, ready};
use std::time::Duration;

use hyper::body::{Body, Bytes, Frame, Incoming, SizeHint};
use hyper::client::conn::http1;
use hyper::header::{
    ACCEPT, ACCEPT_ENCODING, CONTENT_TYPE, COOKIE, HOST, HeaderMap, HeaderName, HeaderValue,
    ORIGIN, SET_COOKIE,
};
use hyper::rt::{Read, ReadBufCursor, Write};
use hyper::{Method, Request, StatusCode};
use prism_host::prima::device::whose::HomeKey;
use prism_host::prima::link::is_refused;
use prism_host::whose::Met;
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::runtime::Handle;
use tokio::task::AbortHandle;
use tokio::time::timeout;
use tokio_rustls::TlsConnector;
use zeroize::Zeroizing;

use crate::dial::{Place, Stream, Trust, Unmet};
use crate::whose::Whose;

/// The most the head of an answer spans.
pub(crate) const MAX_HEAD_BYTES: usize = 64 * 1024;

/// The most connections that are kept for the next request: as many as a host
/// has pieces of an asset on their way.
const MAX_IDLE: usize = 4;

/// How much longer an answer is waited for where a link leads to who gives it.
/// With the page of a home it is less than the host waits for that
/// (`channel::STEP_MS`).
const BY_LINK: Duration = Duration::from_secs(12);

/// The most bytes of a session's cookie.
const MAX_COOKIE_BYTES: usize = 4 * 1024;

pub(crate) fn held<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// A connection as hyper reads and writes one.
pub(crate) struct Io(pub(crate) Stream);

/// The most one read takes.
const READ_BYTES: usize = 16 * 1024;

impl Read for Io {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        mut buf: ReadBufCursor<'_>,
    ) -> Poll<io::Result<()>> {
        let mut bytes = [0; READ_BYTES];
        let room = buf.remaining().min(READ_BYTES);
        let mut read = ReadBuf::new(&mut bytes[..room]);
        ready!(Pin::new(&mut self.0).poll_read(cx, &mut read))?;
        buf.put_slice(read.filled());
        Poll::Ready(Ok(()))
    }
}

impl Write for Io {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        bytes: &[u8],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.0).poll_write(cx, bytes)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.0).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.0).poll_shutdown(cx)
    }
}

/// A body that is there whole.
#[derive(Default)]
pub(crate) struct Whole(Option<Bytes>);

impl From<String> for Whole {
    fn from(text: String) -> Self {
        Self((!text.is_empty()).then(|| text.into()))
    }
}

impl Body for Whole {
    type Data = Bytes;
    type Error = Infallible;

    fn poll_frame(
        mut self: Pin<&mut Self>,
        _: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Bytes>, Infallible>>> {
        Poll::Ready(self.0.take().map(|bytes| Ok(Frame::data(bytes))))
    }

    fn is_end_stream(&self) -> bool {
        self.0.is_none()
    }

    fn size_hint(&self) -> SizeHint {
        SizeHint::with_exact(self.0.as_ref().map_or(0, |bytes| bytes.len() as u64))
    }
}

/// The whole of `body`, or none where it is cut or spans more than `most`.
async fn whole(mut body: Incoming, most: usize) -> Option<Vec<u8>> {
    if body.size_hint().lower() > most as u64 {
        return None;
    }
    let mut whole = Vec::new();
    while let Some(frame) = std::future::poll_fn(|cx| Pin::new(&mut body).poll_frame(cx)).await {
        // Trailers, which nothing here reads.
        let Ok(bytes) = frame.ok()?.into_data() else {
            continue;
        };
        if whole.len() + bytes.len() > most {
            return None;
        }
        whole.extend_from_slice(&bytes);
    }
    Some(whole)
}

/// How much of an answer is read, and for how long it is waited for.
#[derive(Clone, Copy)]
pub(crate) struct Bounds {
    pub(crate) bytes: usize,
    pub(crate) within: Duration,
}

pub(crate) struct Answer {
    pub(crate) status: StatusCode,
    pub(crate) headers: HeaderMap,
    pub(crate) body: Vec<u8>,
}

/// Whether a request is made as this home's own page, under its session.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum As {
    Nobody,
    /// Says the home's origin alone: there is no session yet.
    Page,
    Session,
}

/// What a home answers whose it is, which is a few hundred bytes.
const WHOSE: Bounds = Bounds {
    bytes: 4 * 1024,
    within: Duration::from_secs(10),
};

/// A connection that requests go by, one after another, or that becomes a
/// socket. It ends with whoever asks by it, whatever is still on its way.
pub(crate) struct Connection {
    pub(crate) sender: http1::SendRequest<Whole>,
    runs: AbortHandle,
    /// How it was come by, where it is a home's.
    pub(crate) met: Option<Met>,
}

impl Drop for Connection {
    fn drop(&mut self) {
        self.runs.abort();
    }
}

/// The way to one place, with what is kept for it: its session, what TLS
/// remembers of it, and the connections that are open. None of it is part of
/// any other's, and all of it goes with it.
pub(crate) struct Way {
    pub(crate) place: Place,
    /// Whose it has to be, where it is a home's.
    whose: Option<Whose>,
    trust: Arc<Trust>,
    tls: Mutex<Option<TlsConnector>>,
    /// The cookie as its home gave it, which alone gets it back.
    session: Mutex<Option<Zeroizing<String>>>,
    idle: Mutex<Vec<Connection>>,
    runtime: Handle,
}

impl Way {
    pub(crate) fn to(
        (place, whose): (Place, Option<Whose>),
        trust: Arc<Trust>,
        runtime: Handle,
    ) -> Self {
        Self {
            place,
            whose,
            trust,
            tls: Mutex::default(),
            session: Mutex::default(),
            idle: Mutex::default(),
            runtime,
        }
    }

    async fn dials(&self) -> Result<Stream, Unmet> {
        let tls = if self.place.is_secure() {
            let mut held = held(&self.tls);
            if held.is_none() {
                *held = self.trust.connector();
            }
            held.clone()
        } else {
            None
        };
        let dialed = self.place.dials(tls).await;
        if matches!(dialed, Err(Unmet::Untrusted)) {
            self.trust.begins_anew();
            *held(&self.tls) = None;
        }
        dialed
    }

    /// The request for `target`, as whom it is made by.
    pub(crate) fn request(&self, method: Method, target: &str, by: As) -> Option<Request<Whole>> {
        let mut request = Request::new(Whole::default());
        *request.method_mut() = method;
        *request.uri_mut() = target.parse().ok()?;
        let headers = request.headers_mut();
        headers.insert(HOST, HeaderValue::from_str(&self.place.authority).ok()?);
        if by != As::Nobody {
            headers.insert(ORIGIN, HeaderValue::from_str(&self.place.origin).ok()?);
        }
        if by == As::Session {
            let session = held(&self.session).clone()?;
            let mut cookie = HeaderValue::from_str(&session).ok()?;
            cookie.set_sensitive(true);
            headers.insert(COOKIE, cookie);
        }
        Some(request)
    }

    /// What is answered to a request, whole and within its bounds.
    pub(crate) async fn asks(
        &self,
        mut request: Request<Whole>,
        bounds: Bounds,
    ) -> Result<Answer, Unmet> {
        let plain = HeaderValue::from_static("identity");
        request.headers_mut().insert(ACCEPT_ENCODING, plain);
        let answers = self.answers(request, bounds.bytes);
        // The first connection by a link takes longer, and no request is at
        // fault for that.
        let more = self.place.link().map_or(Duration::ZERO, |_| BY_LINK);
        let answered = timeout(bounds.within + more, answers).await;
        answered.unwrap_or(Err(Unmet::Silent))
    }

    /// Posts `body`, which is of the type `typed`, and what goes `beside` it.
    /// None where no whole answer came.
    pub(crate) async fn posts(
        &self,
        (target, by): (&str, As),
        (typed, body): (&'static str, String),
        beside: Vec<(HeaderName, String)>,
        bounds: Bounds,
    ) -> Option<Answer> {
        let mut request = self.request(Method::POST, target, by)?;
        *request.body_mut() = body.into();
        let headers = request.headers_mut();
        headers.insert(CONTENT_TYPE, HeaderValue::from_static(typed));
        headers.insert(ACCEPT, HeaderValue::from_static("application/json"));
        for (name, value) in beside {
            headers.insert(name, HeaderValue::from_str(&value).ok()?);
        }
        self.asks(request, bounds).await.ok()
    }

    async fn answers(&self, mut request: Request<Whole>, most: usize) -> Result<Answer, Unmet> {
        loop {
            let kept = { held(&self.idle).pop() };
            let is_new = kept.is_none();
            let mut by = match kept {
                Some(by) => by,
                None => self.connects().await?,
            };
            if by.sender.ready().await.is_err() {
                if is_new {
                    return Err(Unmet::Silent);
                }
                continue;
            }
            match by.sender.try_send_request(request).await {
                Ok(response) => {
                    let (head, body) = response.into_parts();
                    let body = whole(body, most).await.ok_or(Unmet::Silent)?;
                    let mut idle = held(&self.idle);
                    if idle.len() < MAX_IDLE && !by.sender.is_closed() {
                        idle.push(by);
                    }
                    return Ok(Answer {
                        status: head.status,
                        headers: head.headers,
                        body,
                    });
                }
                // The other end had closed one that was kept, and nothing of
                // this went by it: it goes by another.
                Err(mut why) => match why.take_message() {
                    Some(unsent) if !is_new => request = unsent,
                    _ => return Err(Unmet::Silent),
                },
            }
        }
    }

    /// A new connection to it, which is the home's where it is to be one's.
    pub(crate) async fn connects(&self) -> Result<Connection, Unmet> {
        let stream = Io(self.dials().await?);
        let mut speaks = http1::Builder::new();
        let speaks = speaks.max_buf_size(MAX_HEAD_BYTES).handshake(stream);
        let (sender, connection) = speaks.await.map_err(|_| Unmet::Silent)?;
        let runs = connection.with_upgrades();
        let runs = self.runtime.spawn(async move { drop(runs.await) });
        let mut by = Connection {
            sender,
            runs: runs.abort_handle(),
            met: None,
        };
        if let Some(whose) = &self.whose {
            by.met = Some(self.asks_whose(whose, &mut by.sender).await?);
        }
        Ok(by)
    }

    /// Asks whose the other end of a new connection is, before anything else is
    /// said there.
    async fn asks_whose(
        &self,
        whose: &Whose,
        by: &mut http1::SendRequest<Whole>,
    ) -> Result<Met, Unmet> {
        let question = whose.question().ok_or(Unmet::Silent)?;
        let request = self.request(Method::GET, &question.target(), As::Nobody);
        let request = request.ok_or(Unmet::Silent)?;
        let asks = async {
            let response = by.send_request(request).await.ok()?;
            let (head, body) = response.into_parts();
            Some((head.status, whole(body, WHOSE.bytes).await))
        };
        let answered = timeout(WHOSE.within, asks).await.ok().flatten();
        match answered.ok_or(Unmet::Silent)? {
            (StatusCode::OK, body) => whose.holds(question, &body.ok_or(Unmet::NoHome)?),
            (status, body) if self.says_nothing(status, body.as_deref().unwrap_or_default()) => {
                Err(Unmet::Silent)
            }
            // Somebody is there who knows nothing of that.
            (_, _) => Err(Unmet::NoHome),
        }
    }

    /// Whether an answer of this `status`, by what it `said`, says nothing of who
    /// is there. Whoever gives it may give another before long. And a home refuses
    /// a device that it does not list at its link whatever that asks for, whose it
    /// is too, for as long as their tunnel stands. After that there is nobody, and
    /// it is the same before: the tunnel leads to who has the link's key, and to no
    /// other. That it says so proves nothing of it. Whatever else is forbidden there
    /// is an answer as at any address.
    pub(crate) fn says_nothing(&self, status: StatusCode, said: &[u8]) -> bool {
        let is_unlisted =
            status == StatusCode::FORBIDDEN && self.place.link().is_some() && is_refused(said);
        is_unlisted || status.is_server_error() || status == StatusCode::TOO_MANY_REQUESTS
    }

    /// The home is known by `key` from now on. What was open before nobody held
    /// to it.
    pub(crate) fn knows(&self, key: HomeKey) {
        if self.whose.as_ref().is_some_and(|whose| whose.knows(key)) {
            self.begins_anew();
        }
    }

    /// Lets the connections go that are kept. What was lost on the way there
    /// may be so for these as well, and none of them would say so.
    pub(crate) fn begins_anew(&self) {
        held(&self.idle).clear();
    }

    /// Keeps the session that `headers` give, in the place of any before.
    /// Whether they give one.
    pub(crate) fn keeps(&self, headers: &HeaderMap) -> bool {
        let session = cookie_of(headers);
        let is_one = session.is_some();
        *held(&self.session) = session;
        is_one
    }
}

/// The one cookie that `headers` give. What it is called is the home's to
/// say: it is given back as it came, to that home and to nobody else.
fn cookie_of(headers: &HeaderMap) -> Option<Zeroizing<String>> {
    let mut all = headers.get_all(SET_COOKIE).iter();
    let (cookie, None) = (all.next()?, all.next()) else {
        return None;
    };
    let pair = cookie.to_str().ok()?.split(';').next()?.trim();
    let (name, value) = pair.split_once('=')?;
    let is_one = !name.is_empty() && !value.is_empty() && pair.len() <= MAX_COOKIE_BYTES;
    is_one.then(|| Zeroizing::new(pair.to_owned()))
}
