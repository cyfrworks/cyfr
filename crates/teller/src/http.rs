// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! One request to one address, over one connection that nothing else uses.
//!
//! A redirect is an answer like any other, and nothing is tried twice.

use std::future::poll_fn;
use std::io;
use std::net::SocketAddr;
use std::pin::Pin;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::task::{Context, Poll, Waker, ready};
use std::{collections::VecDeque, convert::Infallible};

use hyper::body::{Body, Bytes, Frame, Incoming, SizeHint};
use hyper::client::conn::http1;
use hyper::header::{CONTENT_ENCODING, HeaderValue, TRANSFER_ENCODING};
use hyper::{HeaderMap, Request, Response, StatusCode};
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

/// What became of a request, in the order it did.
pub(crate) enum Said {
    Head {
        status: u16,
        headers: Vec<(String, String)>,
    },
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
    /// out: whether the opening that asked is still served.
    pub(crate) admitted: F,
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
        let stream = connect(self.ready.address).await?;
        match self.ready.name.clone() {
            None => self.talk(stream, tell).await,
            Some(name) => {
                let stream = TlsConnector::from(self.tls.clone())
                    .connect(name, stream)
                    .await
                    .map_err(|_| TellerRefusal::TlsFailed)?;
                self.talk(stream, tell).await
            }
        }
    }

    async fn talk<S>(self, stream: S, tell: &mpsc::Sender<Said>) -> Result<(), Failed>
    where
        S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
    {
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
        (self.admitted)()?;

        let mut request = Request::new(self.upload.body());
        *request.method_mut() = self.ready.method;
        *request.uri_mut() = self.ready.target;
        *request.headers_mut() = self.ready.headers;
        let response = sender
            .send_request(request)
            .await
            .map_err(|_| Failed::Cut)?;

        let (head, body) = Response::into_parts(response);
        if head.status == StatusCode::SWITCHING_PROTOCOLS {
            // What follows is no body, and nobody asked for it.
            return said(tell, answer(self.mask, head.status, &head.headers)).await;
        }
        if is_encoded(&head.headers) {
            return Err(TellerRefusal::Unmaskable.into());
        }
        said(tell, answer(self.mask, head.status, &head.headers)).await?;
        relay(body, self.mask, self.response_bytes, tell).await
    }
}

async fn connect(address: SocketAddr) -> Result<TcpStream, TellerRefusal> {
    let stream = TcpStream::connect(address)
        .await
        .map_err(|_| TellerRefusal::ConnectFailed)?;
    stream
        .set_nodelay(true)
        .map_err(|_| TellerRefusal::ConnectFailed)?;
    Ok(stream)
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
fn answer(mask: &Forms, status: StatusCode, headers: &HeaderMap) -> Said {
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
    Said::Head {
        status: status.as_u16(),
        headers,
    }
}

async fn relay(
    mut body: Incoming,
    mask: &Forms,
    limit: u64,
    tell: &mpsc::Sender<Said>,
) -> Result<(), Failed> {
    let mut stream = mask.stream();
    let mut taken = 0;
    while let Some(frame) = poll_fn(|cx| Pin::new(&mut body).poll_frame(cx)).await {
        let Ok(piece) = frame.map_err(|_| Failed::Cut)?.into_data() else {
            // Trailers, which this wire has no place for.
            continue;
        };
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
