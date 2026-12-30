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
use std::net::SocketAddr;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::task::{Context, Poll, Waker, ready};
use std::{collections::VecDeque, convert::Infallible};

use hyper::body::{Body, Bytes, Frame, Incoming, SizeHint};
use hyper::client::conn::http1;
use hyper::header::{CONTENT_ENCODING, HeaderName, HeaderValue, TRANSFER_ENCODING, UPGRADE};
use hyper::{HeaderMap, Request, Response, StatusCode};
use prima::Secret;
use prima::mask::Forms;
use prima::net::{self, FRAMING_HEADERS};
use prima::teller::{MAX_DATA_BYTES, MAX_FRAME_BYTES, TellerRefusal};
use rustls::ClientConfig;
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::net::{TcpSocket, TcpStream};
use tokio::sync::{Notify, mpsc};
#[expect(
    clippy::disallowed_types,
    reason = "the teller is a process of its own, under no home's scope: a set ends its tasks when it is dropped"
)]
use tokio::task::JoinSet;
use tokio_rustls::TlsConnector;
use zeroize::Zeroizing;

use crate::leaving::Leave;
use crate::request::Ready;

/// The request's body on its way from the home to the upstream. A piece of it
/// is passed on once it is written, so that no more of it is held anywhere in
/// this process than the home may have in flight.
#[derive(Clone)]
pub(crate) struct Upload(Arc<Shared>);

struct Shared {
    /// How long it is, whether or not it is all there yet.
    length: u64,
    state: Mutex<State>,
    /// The first of it came.
    begun: Notify,
    /// Some of it was passed on.
    passed: Notify,
}

#[derive(Default)]
struct State {
    held: VecDeque<u8>,
    begun: bool,
    ended: bool,
    /// Passed on and not yet told of.
    passed: usize,
    /// All that was passed on.
    written: u64,
    waker: Option<Waker>,
}

impl Upload {
    pub(crate) fn of(length: u64) -> Self {
        Self(Arc::new(Shared {
            length,
            state: Mutex::default(),
            begun: Notify::new(),
            passed: Notify::new(),
        }))
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.0.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(crate) fn push(&self, bytes: &[u8]) {
        self.comes(|state| state.held.extend(bytes));
    }

    pub(crate) fn end(&self) {
        self.comes(|state| state.ended = true);
    }

    fn comes(&self, what: impl FnOnce(&mut State)) {
        let mut state = self.state();
        what(&mut state);
        state.begun = true;
        if let Some(waker) = state.waker.take() {
            waker.wake();
        }
        drop(state);
        self.0.begun.notify_one();
    }

    /// Waits for the first of it. Nothing is asked of anybody for a home that
    /// is gone by then.
    async fn begun(&self) {
        while !self.state().begun {
            self.0.begun.notified().await;
        }
    }

    /// Whether all of it was passed on.
    fn is_written(&self) -> bool {
        self.state().written == self.0.length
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
}

/// A piece of the body that the client has and has not written yet.
struct Piece {
    bytes: Vec<u8>,
    of: Upload,
}

impl AsRef<[u8]> for Piece {
    fn as_ref(&self) -> &[u8] {
        &self.bytes
    }
}

impl Drop for Piece {
    fn drop(&mut self) {
        let mut state = self.of.state();
        state.passed += self.bytes.len();
        state.written += self.bytes.len() as u64;
        drop(state);
        self.of.0.passed.notify_one();
    }
}

/// The body as the client reads it, which sends its length before it. One that
/// ends before it is that long is no body, and the connection ends with it.
impl Body for Upload {
    type Data = Bytes;
    type Error = Infallible;

    fn poll_frame(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Bytes>, Infallible>>> {
        let mut state = self.state();
        let next = state.held.len().min(MAX_DATA_BYTES);
        if next > 0 {
            let piece = Piece {
                bytes: state.held.drain(..next).collect(),
                of: self.clone(),
            };
            Poll::Ready(Some(Ok(Frame::data(Bytes::from_owner(piece)))))
        } else if state.ended {
            Poll::Ready(None)
        } else {
            state.waker = Some(cx.waker().clone());
            Poll::Pending
        }
    }

    fn is_end_stream(&self) -> bool {
        self.0.length == 0
    }

    fn size_hint(&self) -> SizeHint {
        SizeHint::with_exact(self.0.length)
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
    /// Where its connection goes as it ends.
    pub(crate) leave: &'a Leave,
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
        self.upload.begun().await;
        let (stream, ending) = connect(&self.ready, &self.tls, self.leave).await?;
        self.asks(stream, &ending, tell).await
    }

    /// Speaks over `stream`, whose end is a test's own to see to.
    #[cfg(any(test, feature = "testkit"))]
    pub(crate) async fn talk(self, stream: Wire, tell: &mpsc::Sender<Said>) -> Result<(), Failed> {
        self.asks(stream, &Ending::default(), tell).await
    }

    /// Speaks over `stream`, which is the upstream's.
    async fn asks(
        self,
        stream: Wire,
        ending: &Ending,
        tell: &mpsc::Sender<Said>,
    ) -> Result<(), Failed> {
        let (mut sender, connection) = speaks(stream).await?;
        // Dropped with this future, which ends the connection.
        #[expect(
            clippy::disallowed_types,
            reason = "the connection's one task, which ends with the request it carries"
        )]
        let mut driver = JoinSet::new();
        driver.spawn(connection);
        (self.goes_out)()?;

        let response = sender
            .send_request(request(self.ready, self.upload.clone()))
            .await
            .map_err(|_| Failed::Cut)?;

        let (head, body) = Response::into_parts(response);
        comes_whole(head.status, &head.headers)?;
        let told = answer(self.mask, head.status, &head.headers);
        if head.status == StatusCode::SWITCHING_PROTOCOLS {
            // What follows is no body, and nobody asked for it.
            return said(tell, Said::Head(told)).await;
        }
        if is_encoded(&head.headers) {
            return Err(TellerRefusal::Unmaskable.into());
        }
        said(tell, Said::Head(told)).await?;
        relay(body, self.mask, self.response_bytes, tell).await?;
        // An upstream may answer before it has the request.
        if self.upload.is_written() {
            ending.is_clean();
        }
        Ok(())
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
    leave: &Leave,
    goes_out: impl Fn() -> Result<(), TellerRefusal>,
) -> Result<(StatusCode, Secret<Vec<u8>>), Failed> {
    let (stream, ending) = connect(&ready, tls, leave).await?;
    let (mut sender, connection) = speaks(stream).await?;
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
    comes_whole(head.status, &head.headers)?;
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
    ending.is_clean();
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
    leave: &Leave,
    goes_out: impl Fn() -> Result<(), TellerRefusal>,
) -> Result<Upgraded, Failed> {
    let (stream, ending) = connect(&ready, tls, leave).await?;
    let (mut sender, mut connection) = speaks(stream).await?;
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
    comes_whole(head.status(), head.headers())?;
    let told = answer(mask, head.status(), head.headers());
    if head.status() != StatusCode::SWITCHING_PROTOCOLS {
        // It has all it was asked, which had no body.
        ending.is_clean();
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

/// What the kernel holds of a request that its upstream has not taken. Left to
/// itself it is megabytes for each, which are the teller's own memory. No more
/// than about this goes out in the time an upstream takes to say it has it.
const UNSENT_BYTES: u32 = 64 * 1024;

/// How a connection to an upstream ends. It is reset, whatever became of it:
/// what the upstream has not taken by then the kernel would keep for minutes,
/// which is the teller's own memory, for nobody. One whose request was taken
/// and answered whole is closed instead, once whoever takes it has all of it
/// (`leaving.rs`). A socket is never one of those.
#[derive(Clone, Default)]
struct Ending(Arc<AtomicBool>);

impl Ending {
    /// The request was taken, and its answer read.
    fn is_clean(&self) {
        self.0.store(true, Ordering::Relaxed);
    }
}

/// The connection itself, which ends as `ending` says when it is dropped.
struct Dialed {
    stream: TcpStream,
    ending: Ending,
    leave: Leave,
}

impl Drop for Dialed {
    fn drop(&mut self) {
        if self.ending.0.load(Ordering::Relaxed) {
            self.leave.take(&self.stream);
        } else {
            // It does not fail for a socket that is open.
            let _ = self.stream.set_zero_linger();
        }
    }
}

impl AsyncRead for Dialed {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        into: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        Pin::new(&mut self.stream).poll_read(cx, into)
    }
}

impl AsyncWrite for Dialed {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        bytes: &[u8],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.stream).poll_write(cx, bytes)
    }

    fn is_write_vectored(&self) -> bool {
        self.stream.is_write_vectored()
    }

    fn poll_write_vectored(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        pieces: &[io::IoSlice<'_>],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.stream).poll_write_vectored(cx, pieces)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.stream).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.stream).poll_shutdown(cx)
    }
}

/// A connection to `address`, which says at once what it is given.
async fn dial(address: SocketAddr) -> io::Result<TcpStream> {
    let socket = if address.is_ipv4() {
        TcpSocket::new_v4()?
    } else {
        TcpSocket::new_v6()?
    };
    socket.set_send_buffer_size(UNSENT_BYTES)?;
    socket.set_nodelay(true)?;
    socket.connect(address).await
}

/// Connects to where `ready` goes, and holds the other end to the name it
/// is to be.
async fn connect(
    ready: &Ready,
    tls: &Arc<ClientConfig>,
    leave: &Leave,
) -> Result<(Wire, Ending), TellerRefusal> {
    let stream = dial(ready.address)
        .await
        .map_err(|_| TellerRefusal::ConnectFailed)?;
    let ending = Ending::default();
    let stream = Dialed {
        stream,
        ending: ending.clone(),
        leave: leave.clone(),
    };
    let wire: Wire = match ready.name.clone() {
        None => Box::new(stream),
        Some(name) => {
            let stream = TlsConnector::from(tls.clone())
                .connect(name, stream)
                .await
                .map_err(|_| TellerRefusal::TlsFailed)?;
            Box::new(stream)
        }
    };
    Ok((wire, ending))
}

/// The most of an answer's head that is read. The home is told of it in one
/// frame, and not of what framed its body nor of a credential it has: with
/// those it may be longer than that.
const MAX_HEAD_BYTES: usize = 2 * MAX_FRAME_BYTES;

type Speaks<B> = (http1::SendRequest<B>, http1::Connection<Io<Wire>, B>);

/// Speaks HTTP over `stream`.
async fn speaks<B>(stream: Wire) -> Result<Speaks<B>, TellerRefusal>
where
    B: Body<Data = Bytes, Error = Infallible> + 'static,
{
    let mut speaks = http1::Builder::new();
    let speaks = speaks.max_buf_size(MAX_HEAD_BYTES).handshake(Io(stream));
    speaks.await.map_err(|_| TellerRefusal::ConnectFailed)
}

async fn said(tell: &mpsc::Sender<Said>, said: Said) -> Result<(), Failed> {
    tell.send(said).await.map_err(|_| Failed::Cut)
}

/// Fails for an answer that is a part, whatever it answers: of a credential
/// that is echoed in two, neither half is found.
fn comes_whole(status: StatusCode, headers: &HeaderMap) -> Result<(), TellerRefusal> {
    let names = headers.keys().map(HeaderName::as_str);
    if net::is_a_part(status.as_u16(), names) {
        return Err(TellerRefusal::Unmaskable);
    }
    Ok(())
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
/// searched form by form would leave the beginning of the first one. A value
/// is whole, and none of it is told before all of it is: nothing is kept
/// back for anybody to see.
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

/// Passes `body` on with the credential masked. Whoever asked may have
/// chosen what it says, and was not given the credential: so it is passed on
/// a set length behind where it has come to, or as far as a line of it has
/// ended, and how much of it came through says nothing of what the credential
/// begins with.
async fn relay(
    mut body: Incoming,
    mask: &Forms,
    limit: u64,
    tell: &mpsc::Sender<Said>,
) -> Result<(), Failed> {
    let mut lagging = mask.lagging();
    let mut taken = 0;
    while let Some(piece) = next_piece(&mut body).await? {
        taken += piece.len() as u64;
        if taken > limit {
            return Err(TellerRefusal::TooLarge.into());
        }
        let bytes = lagging.push(&piece);
        if !bytes.is_empty() {
            said(tell, Said::Data(bytes)).await?;
        }
    }
    let bytes = lagging.finish();
    if !bytes.is_empty() {
        said(tell, Said::Data(bytes)).await?;
    }
    Ok(())
}

/// A stream of tokio's as the client reads and writes one.
struct Io<S>(S);

/// The most one read takes.
const READ_BYTES: usize = 8 * 1024;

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

    /// What the client is to write it keeps as it was given that, and copies
    /// none of it.
    fn is_write_vectored(&self) -> bool {
        self.0.is_write_vectored()
    }

    fn poll_write_vectored(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        pieces: &[io::IoSlice<'_>],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.0).poll_write_vectored(cx, pieces)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.0).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.0).poll_shutdown(cx)
    }
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use tokio::time::timeout;

    use super::*;
    use crate::policy::Policy;

    /// What an upstream does not take is not passed on, however ready the
    /// client is to have it: the home is told of no more than was written, and
    /// has no credit for another piece.
    #[tokio::test]
    async fn a_piece_is_passed_on_once_it_is_written() {
        let whole = vec![b'x'; 2 * MAX_DATA_BYTES];
        let upload = Upload::of(whole.len() as u64);
        upload.push(&whole);
        upload.end();
        let mask = Forms::of_credentials(&["sk-1"]);
        let (mut upstream, ours) = tokio::io::duplex(1024);
        let sending = Sending {
            ready: Ready {
                name: None,
                address: SocketAddr::from(([127, 0, 0, 1], 0)),
                method: hyper::Method::POST,
                target: hyper::Uri::from_static("/"),
                headers: HeaderMap::new(),
            },
            upload: upload.clone(),
            mask: &mask,
            tls: Policy::nothing_more().tls(),
            response_bytes: 1024,
            leave: &crate::leaving::places().0,
            goes_out: || Ok(()),
        };
        let (tell, _heard) = mpsc::channel(1);
        let talks = sending.talk(Box::new(ours), &tell);
        let looks = async {
            let soon = Duration::from_millis(50);
            assert!(timeout(soon, upload.passed()).await.is_err());
            // Its head, and one piece and some of the next.
            let mut taken = vec![0; MAX_DATA_BYTES + 2048];
            tokio::io::AsyncReadExt::read_exact(&mut upstream, &mut taken)
                .await
                .unwrap();
            assert_eq!(upload.passed().await, MAX_DATA_BYTES);
            assert!(timeout(soon, upload.passed()).await.is_err());
        };
        tokio::select! {
            _ = talks => panic!("nobody answered"),
            () = looks => {}
        }
    }
}
