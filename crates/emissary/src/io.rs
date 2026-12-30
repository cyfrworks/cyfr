// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What stands between tokio and hyper: a connection, a clock and a whole
//! body, each as hyper asks for one.

use std::convert::Infallible;
use std::io::{self, IoSlice};
use std::pin::Pin;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::task::{Context, Poll, ready};
use std::time::{Duration, Instant};

use hyper::Request;
use hyper::body::{Body, Bytes, Frame, Incoming, SizeHint};
use hyper::rt::{Read, ReadBufCursor, Sleep, Timer, Write};
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::time::timeout;

/// A connection of tokio's as hyper reads and writes one.
pub struct Io<C>(pub C);

/// How long whoever is at the other end of a connection may take nothing of
/// what is written to it. One that goes on taking, however slowly, is not cut
/// off.
const TAKEN_WITHIN: Duration = Duration::from_secs(60);

/// A connection a request came by. It fails once nothing of an answer was
/// taken for too long, and with it goes all the home keeps for that answer.
pub(crate) struct Taking<C> {
    pub(crate) connection: C,
    /// Runs while the connection takes nothing more.
    waits: Option<Pin<Box<tokio::time::Sleep>>>,
}

impl<C> Taking<C> {
    pub(crate) fn of(connection: C) -> Self {
        Self {
            connection,
            waits: None,
        }
    }

    /// What came of a write, or that it has waited for too long.
    fn wrote(
        &mut self,
        cx: &mut Context<'_>,
        wrote: Poll<io::Result<usize>>,
    ) -> Poll<io::Result<usize>> {
        if wrote.is_ready() {
            self.waits = None;
            return wrote;
        }
        let sleep = || Box::pin(tokio::time::sleep(TAKEN_WITHIN));
        let waits = self.waits.get_or_insert_with(sleep);
        let over = waits.as_mut().poll(cx);
        over.map(|()| Err(io::ErrorKind::TimedOut.into()))
    }
}

impl<C: AsyncRead + Unpin> AsyncRead for Taking<C> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        into: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        Pin::new(&mut self.connection).poll_read(cx, into)
    }
}

impl<C: AsyncWrite + Unpin> AsyncWrite for Taking<C> {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        bytes: &[u8],
    ) -> Poll<io::Result<usize>> {
        let wrote = Pin::new(&mut self.connection).poll_write(cx, bytes);
        self.wrote(cx, wrote)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.connection).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.connection).poll_shutdown(cx)
    }

    fn poll_write_vectored(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        bytes: &[IoSlice<'_>],
    ) -> Poll<io::Result<usize>> {
        let wrote = Pin::new(&mut self.connection).poll_write_vectored(cx, bytes);
        self.wrote(cx, wrote)
    }

    fn is_write_vectored(&self) -> bool {
        self.connection.is_write_vectored()
    }
}

/// The most one read takes.
const READ_BYTES: usize = 16 * 1024;

impl<C: AsyncRead + Unpin> Read for Io<C> {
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

impl<C: AsyncWrite + Unpin> Write for Io<C> {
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

    fn poll_write_vectored(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        bytes: &[IoSlice<'_>],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.0).poll_write_vectored(cx, bytes)
    }

    fn is_write_vectored(&self) -> bool {
        self.0.is_write_vectored()
    }
}

/// tokio's clock, for the time a request's head may take.
pub(crate) struct Clock;

struct Nap(Pin<Box<tokio::time::Sleep>>);

impl Future for Nap {
    type Output = ();

    fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<()> {
        self.0.as_mut().poll(cx)
    }
}

impl Sleep for Nap {}

impl Timer for Clock {
    fn now(&self) -> Instant {
        tokio::time::Instant::now().into_std()
    }

    fn sleep(&self, duration: Duration) -> Pin<Box<dyn Sleep>> {
        Box::pin(Nap(Box::pin(tokio::time::sleep(duration))))
    }

    fn sleep_until(&self, deadline: Instant) -> Pin<Box<dyn Sleep>> {
        Box::pin(Nap(Box::pin(tokio::time::sleep_until(deadline.into()))))
    }
}

/// A body that is there whole.
#[derive(Default)]
pub struct Whole(Option<Bytes>);

impl From<Bytes> for Whole {
    fn from(bytes: Bytes) -> Self {
        Self((!bytes.is_empty()).then_some(bytes))
    }
}

/// Bytes, and what is kept for as long as any of them are still to be
/// written.
struct Kept<T>(Bytes, T);

impl<T> AsRef<[u8]> for Kept<T> {
    fn as_ref(&self) -> &[u8] {
        &self.0
    }
}

impl Whole {
    /// The same body, which keeps `held` until the last of it is written.
    /// Over a connection that takes several pieces at once, as every socket
    /// does, hyper writes a body's own bytes and no copy of them.
    pub(crate) fn keeping<T: Send + 'static>(self, held: T) -> Self {
        Self(self.0.map(|bytes| Bytes::from_owner(Kept(bytes, held))))
    }
}

impl Body for Whole {
    type Data = Bytes;
    type Error = Infallible;

    fn poll_frame(
        mut self: Pin<&mut Self>,
        _cx: &mut Context<'_>,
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

/// Why a body was not read.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unread {
    TooLarge,
    /// It ended before it was whole.
    Cut,
}

/// The whole of `body`, of at most `most` bytes.
pub async fn read<B>(mut body: B, most: usize) -> Result<Vec<u8>, Unread>
where
    B: Body<Data = Bytes> + Unpin,
{
    // Whatever says it is longer is not read at all.
    if body.size_hint().lower() > most as u64 {
        return Err(Unread::TooLarge);
    }
    let mut whole = Vec::new();
    while let Some(frame) = std::future::poll_fn(|cx| Pin::new(&mut body).poll_frame(cx)).await {
        let frame = frame.map_err(|_| Unread::Cut)?;
        // Trailers, which nothing here reads.
        let Ok(bytes) = frame.into_data() else {
            continue;
        };
        if whole.len() + bytes.len() > most {
            return Err(Unread::TooLarge);
        }
        whole.extend_from_slice(&bytes);
    }
    Ok(whole)
}

/// The most of a body nobody needed that is read all the same, and for how
/// long: what a call that is refused by its head has behind it, and no more.
const LEFT_BYTES: usize = 8 * 1024;
const LEFT_WITHIN: Duration = Duration::from_secs(1);

type Slot = Arc<Mutex<Option<Incoming>>>;

fn lock(slot: &Slot) -> MutexGuard<'_, Option<Incoming>> {
    slot.lock().unwrap_or_else(PoisonError::into_inner)
}

/// The body of a request as it comes. One that nobody began to read, of a
/// request that was answered by its head, is not lost with it: it is in
/// `Left`. Whoever began to read one and gave it up has waited for it already.
pub(crate) struct Arriving {
    body: Option<Incoming>,
    is_begun: bool,
    left: Slot,
}

impl Body for Arriving {
    type Data = Bytes;
    type Error = hyper::Error;

    fn poll_frame(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Bytes>, hyper::Error>>> {
        self.is_begun = true;
        match &mut self.body {
            Some(body) => Pin::new(body).poll_frame(cx),
            None => Poll::Ready(None),
        }
    }

    fn is_end_stream(&self) -> bool {
        self.body.as_ref().is_none_or(Body::is_end_stream)
    }

    fn size_hint(&self) -> SizeHint {
        self.body
            .as_ref()
            .map_or_else(|| SizeHint::with_exact(0), Body::size_hint)
    }
}

impl Drop for Arriving {
    fn drop(&mut self) {
        let unread = self.body.take().filter(|_| !self.is_begun);
        *lock(&self.left) = unread.filter(|body| !body.is_end_stream());
    }
}

/// What is left of a request's body once the request was looked at.
pub(crate) struct Left(Slot);

/// `request`, and what will be left of its body.
pub(crate) fn arriving(request: Request<Incoming>) -> (Request<Arriving>, Left) {
    let left = Slot::default();
    let of = left.clone();
    let request = request.map(|body| Arriving {
        body: Some(body),
        is_begun: false,
        left: of,
    });
    (request, Left(left))
}

impl Left {
    /// Takes what is still to come of a small body. Whoever writes a request
    /// writes its head and its body one after the other, and is cut off in the
    /// second where the connection is closed on an answer to the first: a
    /// proxy says then that the home is broken, and never what it answered. A
    /// large body, and one that does not come, is not waited for, and nor is
    /// any while there is no `room` for one more that waits.
    pub(crate) async fn comes<T>(self, room: impl FnOnce() -> Option<T>) {
        let left = lock(&self.0).take();
        if let Some(left) = left
            && let Some(_room) = room()
        {
            let _ = timeout(LEFT_WITHIN, read(left, LEFT_BYTES)).await;
        }
    }
}
