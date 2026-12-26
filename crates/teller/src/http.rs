// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! One request to one address, over one connection that nothing else uses:
//! a home's own, whose answer is masked and passed on (`Sending`), one of
//! the teller's, whose answer it reads itself (`fetch`), and one that opens
//! a socket (`upgrade`).
//!
//! A redirect is an answer like any other, and nothing is tried twice.

use std::future::poll_fn;
use std::io;
use std::pin::Pin;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::task::{Context, Poll, Waker, ready};
use std::{collections::VecDeque, convert::Infallible};

use hyper::body::{Body, Bytes, Frame, Incoming, SizeHint};
use hyper::client::conn::http1;
use hyper::header::{CONTENT_ENCODING, HeaderValue, TRANSFER_ENCODING, UPGRADE};
use hyper::{HeaderMap, Request, Response, StatusCode};
use prima::Secret;
use prima::mask::Forms;
use prima::net::FRAMING_HEADERS;
use prima::teller::{MAX_FRAME_BYTES, TellerRefusal};
use rustls::ClientConfig;
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::net::TcpStream;
use tokio::sync::{Notify, mpsc};
#[expect(
    clippy::disallowed_types,
    reason = "the teller is a process of its own, under no home's scope: a set ends its tasks when it is dropped"
)]
use tokio::task::JoinSet;
use tokio_rustls::TlsConnector;
use zeroize::Zeroizing;

use crate::request::Ready;

/// The request's body on its way from the home to the upstream. It holds no
/// more than the home may have in flight.
#[derive(Clone, Default)]
pub(crate) struct Upload(Arc<Shared>);

#[derive(Default)]
struct Shared {
    state: Mutex<State>,
    /// The body is whole, or too long to be waited for.
    settled: Notify,
    /// Some of it was passed on.
    passed: Notify,
}

#[derive(Default)]
struct State {
    held: VecDeque<u8>,
    ended: bool,
    settled: bool,
    /// Passed on and not yet told of.
    passed: usize,
    waker: Option<Waker>,
}

impl Upload {
    fn state(&self) -> MutexGuard<'_, State> {
        self.0.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(crate) fn push(&self, bytes: &[u8]) {
        let mut state = self.state();
        state.held.extend(bytes);
        if let Some(waker) = state.waker.take() {
            waker.wake();
        }
    }

    pub(crate) fn end(&self) {
        let mut state = self.state();
        state.ended = true;
        if let Some(waker) = state.waker.take() {
            waker.wake();
        }
        drop(state);
        self.settle();
    }

    /// Says that the request goes out now, whether its body is whole or not.
    pub(crate) fn settle(&self) {
        self.state().settled = true;
        self.0.settled.notify_one();
    }

    async fn settled(&self) {
        while !self.state().settled {
            self.0.settled.notified().await;
        }
    }

    /// How many bytes were passed on since this last answered.
    pub(crate) async fn passed(&self) -> usize {
        loop {
            let passed = std::mem::take(&mut self.state().passed);
            if passed > 0 {
                return passed;
            }
            self.0.passed.notified().await;
        }
    }

    /// The body as the client reads it. One that is whole says how long it
    /// is, and is sent with its length; any other goes out in chunks.
    fn body(&self) -> Outgoing {
        let state = self.state();
        Outgoing {
            length: state.ended.then_some(state.held.len() as u64),
            upload: self.clone(),
        }
    }
}

struct Outgoing {
    upload: Upload,
    length: Option<u64>,
}

impl Body for Outgoing {
    type Data = Bytes;
    type Error = Infallible;

    fn poll_frame(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Bytes>, Infallible>>> {
        let mut state = self.upload.state();
        let next = state.held.len().min(MAX_FRAME_BYTES);
        if next > 0 {
            let bytes: Vec<u8> = state.held.drain(..next).collect();
            state.passed += next;
            drop(state);
            self.upload.0.passed.notify_one();
            Poll::Ready(Some(Ok(Frame::data(bytes.into()))))
        } else if state.ended {
            Poll::Ready(None)
        } else {
            state.waker = Some(cx.waker().clone());
            Poll::Pending
        }
    }

    fn is_end_stream(&self) -> bool {
        self.length == Some(0)
    }

    fn size_hint(&self) -> SizeHint {
        self.length.map(SizeHint::with_exact).unwrap_or_default()
    }
}

/// An answer's head, with the credential masked.
pub(crate) struct Head {
    pub(crate) status: u16,
    pub(crate) headers: Vec<(String, String)>,
}

/// What became of a request, in the order it did.
pub(crate) enum Said {
    Head(Head),
    Data(Vec<u8>),
    /// The answer was whole.
    End,
    Failed(Failed),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Failed {
    /// A rule says why, and the rest of the answer is not passed on.
    Refused(TellerRefusal),
    /// The connection ended with the request sent, in part at least, and
    /// its answer not whole: nobody can say whether it was done.
    Cut,
}

impl From<TellerRefusal> for Failed {
    fn from(why: TellerRefusal) -> Self {
        Self::Refused(why)
    }
}

/// How one request is sent.
pub(crate) struct Sending<'a, F> {
    pub(crate) ready: Ready,
    pub(crate) upload: Upload,
    pub(crate) mask: &'a Forms,
    pub(crate) tls: Arc<ClientConfig>,
    pub(crate) response_bytes: u64,
    /// Asked once the connection is made, before a byte of the request goes
    /// out: whether it does. Once this says so, some of it may have.
    pub(crate) goes_out: F,
}

impl<F: Fn() -> Result<(), TellerRefusal>> Sending<'_, F> {
    /// Sends it, and says into `tell` what comes of it. The last thing said
    /// is `End` or `Failed`.
    pub(crate) async fn run(self, tell: mpsc::Sender<Said>) {
        let last = match self.dial(&tell).await {
            Ok(()) => Said::End,
            Err(why) => Said::Failed(why),
        };
        // Whoever listened may have gone, and the request with them.
        let _ = tell.send(last).await;
    }

    async fn dial(self, tell: &mpsc::Sender<Said>) -> Result<(), Failed> {
        self.upload.settled().await;
        let stream = connect(&self.ready, &self.tls).await?;
        self.talk(stream, tell).await
    }

    /// Speaks over `stream`, which is the upstream's.
    pub(crate) async fn talk(self, stream: Wire, tell: &mpsc::Sender<Said>) -> Result<(), Failed> {
        let (mut sender, connection) = http1::handshake(Io(stream))
            .await
            .map_err(|_| TellerRefusal::ConnectFailed)?;
        // Dropped with this future, which ends the connection.
        #[expect(
            clippy::disallowed_types,
            reason = "the connection's one task, which ends with the request it carries"
        )]
        let mut driver = JoinSet::new();
        driver.spawn(connection);
        (self.goes_out)()?;

        let response = sender
            .send_request(request(self.ready, self.upload.body()))
            .await
            .map_err(|_| Failed::Cut)?;

        let (head, body) = Response::into_parts(response);
        let told = answer(self.mask, head.status, &head.headers);
        if head.status == StatusCode::SWITCHING_PROTOCOLS {
            // What follows is no body, and nobody asked for it.
            return said(tell, Said::Head(told)).await;
        }
        if is_encoded(&head.headers) {
            return Err(TellerRefusal::Unmaskable.into());
        }
        said(tell, Said::Head(told)).await?;
        relay(body, self.mask, self.response_bytes, tell).await
    }
}

fn request<B>(ready: Ready, body: B) -> Request<B> {
    let mut request = Request::new(body);
    *request.method_mut() = ready.method;
    *request.uri_mut() = ready.target;
    *request.headers_mut() = ready.headers;
    request
}

/// A body that is whole, and zeroed once it was sent.
struct Whole(Option<Bytes>);

impl Whole {
    fn new(body: Zeroizing<Vec<u8>>) -> Self {
        Self((!body.is_empty()).then(|| Bytes::from_owner(body)))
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

/// Sends `body` and reads the answer whole, up to `most` bytes of it. The
/// teller asks this for itself: nothing of it reaches the home as it is.
pub(crate) async fn fetch(
    ready: Ready,
    body: Zeroizing<Vec<u8>>,
    tls: &Arc<ClientConfig>,
    most: usize,
    goes_out: impl Fn() -> Result<(), TellerRefusal>,
) -> Result<(StatusCode, Secret<Vec<u8>>), Failed> {
    let stream = connect(&ready, tls).await?;
    let (mut sender, connection) = http1::handshake(Io(stream))
        .await
        .map_err(|_| TellerRefusal::ConnectFailed)?;
    #[expect(
        clippy::disallowed_types,
        reason = "the connection's one task, which ends with the request it carries"
    )]
    let mut driver = JoinSet::new();
    driver.spawn(connection);
    goes_out()?;
    let response = sender
        .send_request(request(ready, Whole::new(body)))
        .await
        .map_err(|_| Failed::Cut)?;
    let (head, mut body) = Response::into_parts(response);
    if is_encoded(&head.headers) {
        return Err(TellerRefusal::Unmaskable.into());
    }
    // Room for all it may be, so that no part is left where it grew from.
    let mut whole = Zeroizing::new(Vec::with_capacity(most));
    while let Some(piece) = next_piece(&mut body).await? {
        if whole.len() + piece.len() > most {
            return Err(TellerRefusal::TooLarge.into());
        }
        whole.extend_from_slice(&piece);
    }
    Ok((head.status, Secret::new(std::mem::take(&mut *whole))))
}

/// What came of asking for a socket.
pub(crate) struct Upgraded {
    pub(crate) head: Head,
    /// The socket, if it is one, and what of it came with the head. Of any
    /// other answer the head is all that is told.
    pub(crate) open: Option<(Wire, Bytes)>,
}

/// Asks for a WebSocket. It is one only without an extension: what one
/// changes, no credential is found in.
pub(crate) async fn upgrade(
    ready: Ready,
    mask: &Forms,
    tls: &Arc<ClientConfig>,
    goes_out: impl Fn() -> Result<(), TellerRefusal>,
) -> Result<Upgraded, Failed> {
    let stream = connect(&ready, tls).await?;
    let (mut sender, mut connection) = http1::handshake(Io(stream))
        .await
        .map_err(|_| TellerRefusal::ConnectFailed)?;
    goes_out()?;
    let asked = sender.send_request(request(ready, Whole(None)));
    tokio::pin!(asked);
    // The connection is driven here and not by a task: once it is upgraded,
    // its stream is taken back out of it.
    let mut is_driven = true;
    let response = loop {
        tokio::select! {
            response = &mut asked => break response,
            _ = poll_fn(|cx| connection.poll_without_shutdown(cx)), if is_driven => is_driven = false,
        }
    };
    let head = response.map_err(|_| Failed::Cut)?;
    let told = answer(mask, head.status(), head.headers());
    if head.status() != StatusCode::SWITCHING_PROTOCOLS {
        return Ok(Upgraded {
            head: told,
            open: None,
        });
    }
    let is_socket = |value: &HeaderValue| value.as_bytes().eq_ignore_ascii_case(b"websocket");
    if !head.headers().get(UPGRADE).is_some_and(is_socket)
        || head.headers().contains_key("sec-websocket-extensions")
    {
        return Err(TellerRefusal::Unmaskable.into());
    }
    if is_driven {
        poll_fn(|cx| connection.poll_without_shutdown(cx))
            .await
            .map_err(|_| Failed::Cut)?;
    }
    let parts = connection.into_parts();
    Ok(Upgraded {
        head: told,
        open: Some((parts.io.0, parts.read_buf)),
    })
}

/// A connection to an upstream, secured or not.
pub(crate) trait Duplex: AsyncRead + AsyncWrite + Unpin + Send {}
impl<S: AsyncRead + AsyncWrite + Unpin + Send> Duplex for S {}
pub(crate) type Wire = Box<dyn Duplex>;

/// Connects to where `ready` goes, and holds the other end to the name it
/// is to be.
async fn connect(ready: &Ready, tls: &Arc<ClientConfig>) -> Result<Wire, TellerRefusal> {
    let stream = TcpStream::connect(ready.address)
        .await
        .map_err(|_| TellerRefusal::ConnectFailed)?;
    stream
        .set_nodelay(true)
        .map_err(|_| TellerRefusal::ConnectFailed)?;
    match ready.name.clone() {
        None => Ok(Box::new(stream)),
        Some(name) => {
            let stream = TlsConnector::from(tls.clone())
                .connect(name, stream)
                .await
                .map_err(|_| TellerRefusal::TlsFailed)?;
            Ok(Box::new(stream))
        }
    }
}

async fn said(tell: &mpsc::Sender<Said>, said: Said) -> Result<(), Failed> {
    tell.send(said).await.map_err(|_| Failed::Cut)
}

/// Whether the body is in any form but its own.
fn is_encoded(headers: &HeaderMap) -> bool {
    let other_than = |name, plain: &str| {
        let is_plain =
            |value: &HeaderValue| value.as_bytes().eq_ignore_ascii_case(plain.as_bytes());
        !headers.get_all(name).iter().all(is_plain)
    };
    other_than(CONTENT_ENCODING, "identity") || other_than(TRANSFER_ENCODING, "chunked")
}

/// A header's value with the credential masked as the body's bytes are: in
/// one pass, the form that begins first. Of two forms that overlap, a text
/// searched form by form would leave the beginning of the first one.
fn masked(mask: &Forms, value: &[u8]) -> Vec<u8> {
    let mut stream = mask.stream();
    let mut masked = stream.push(value);
    masked.extend(stream.finish());
    masked
}

/// The head with the credential masked, and without what framed the body
/// on its way here.
fn answer(mask: &Forms, status: StatusCode, headers: &HeaderMap) -> Head {
    let headers = headers
        .iter()
        .filter(|(name, _)| !FRAMING_HEADERS.contains(&name.as_str()))
        .filter(|(name, _)| !mask.is_in_name(name.as_str()))
        .map(|(name, value)| {
            let value = masked(mask, value.as_bytes());
            let value = String::from_utf8_lossy(&value).into_owned();
            (name.as_str().to_owned(), value)
        })
        .collect();
    Head {
        status: status.as_u16(),
        headers,
    }
}

/// The next bytes of `body`, or none once it is over.
async fn next_piece(body: &mut Incoming) -> Result<Option<Bytes>, Failed> {
    while let Some(frame) = poll_fn(|cx| Pin::new(&mut *body).poll_frame(cx)).await {
        // Anything but data is trailers, which this wire has no place for.
        if let Ok(piece) = frame.map_err(|_| Failed::Cut)?.into_data() {
            return Ok(Some(piece));
        }
    }
    Ok(None)
}

async fn relay(
    mut body: Incoming,
    mask: &Forms,
    limit: u64,
    tell: &mpsc::Sender<Said>,
) -> Result<(), Failed> {
    let mut stream = mask.stream();
    let mut taken = 0;
    while let Some(piece) = next_piece(&mut body).await? {
        taken += piece.len() as u64;
        if taken > limit {
            return Err(TellerRefusal::TooLarge.into());
        }
        let bytes = stream.push(&piece);
        if !bytes.is_empty() {
            said(tell, Said::Data(bytes)).await?;
        }
    }
    let bytes = stream.finish();
    if !bytes.is_empty() {
        said(tell, Said::Data(bytes)).await?;
    }
    Ok(())
}

/// A stream of tokio's as the client reads and writes one.
struct Io<S>(S);

/// The most one read takes.
const READ_BYTES: usize = 16 * 1024;

impl<S: AsyncRead + Unpin> hyper::rt::Read for Io<S> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        mut buf: hyper::rt::ReadBufCursor<'_>,
    ) -> Poll<io::Result<()>> {
        let mut bytes = [0; READ_BYTES];
        let room = buf.remaining().min(READ_BYTES);
        let mut read = ReadBuf::new(&mut bytes[..room]);
        ready!(Pin::new(&mut self.0).poll_read(cx, &mut read))?;
        buf.put_slice(read.filled());
        Poll::Ready(Ok(()))
    }
}

impl<S: AsyncWrite + Unpin> hyper::rt::Write for Io<S> {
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
