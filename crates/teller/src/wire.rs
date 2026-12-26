// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! One connection to the home: frames in, frames out, and the order and the
//! credit both are held to.

use std::io;

use prima::teller::{
    End, Exchange, FRAME_HEAD_BYTES, Frame, FrameKind, MAX_FRAME_BYTES, WireRefusal,
};
use tokio::io::AsyncWriteExt as _;
use tokio::io::Interest;
use tokio::net::UnixStream;

/// The connection is over.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Gone {
    /// The home ended it.
    Closed,
    /// The home sent what this wire has no place for.
    Broke(WireRefusal),
}

impl From<WireRefusal> for Gone {
    fn from(why: WireRefusal) -> Self {
        Self::Broke(why)
    }
}

/// What a turn of the connection came to.
#[derive(Debug)]
pub(crate) enum Turn {
    /// The home sent this.
    Took(Frame),
    /// All that was said is written.
    Written,
}

pub(crate) struct Home {
    stream: UnixStream,
    exchange: Exchange,
    unread: Vec<u8>,
    unwritten: Vec<u8>,
}

/// Whether a read or a write only has to be tried again.
fn again(why: &io::Error) -> bool {
    matches!(
        why.kind(),
        io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted
    )
}

impl Home {
    pub(crate) fn new(stream: UnixStream) -> Self {
        Self {
            stream,
            exchange: Exchange::new(),
            unread: Vec::new(),
            unwritten: Vec::new(),
        }
    }

    /// Puts a frame in line. One this wire refuses changes nothing.
    pub(crate) fn say(&mut self, frame: impl Into<Frame>) -> Result<(), WireRefusal> {
        let frame = frame.into();
        let bytes = frame.write()?;
        self.exchange.pass(End::Teller, &frame)?;
        self.unwritten.extend(bytes);
        Ok(())
    }

    /// Whether the home may be waiting for an `ack` before it goes on.
    pub(crate) fn home_is_full(&self) -> bool {
        self.exchange.room(End::Home) < MAX_FRAME_BYTES
    }

    /// Says as much of `left` as there is credit for and as a turn should
    /// write, a frame at a time.
    pub(crate) fn say_from(&mut self, left: &mut Vec<u8>) -> Result<(), WireRefusal> {
        while !left.is_empty() && self.unwritten.len() < MAX_FRAME_BYTES {
            let next = left.len().min(MAX_FRAME_BYTES);
            if self.exchange.room(End::Teller) < next {
                break;
            }
            let rest = left.split_off(next);
            self.say(Frame::Data(std::mem::replace(left, rest)))?;
        }
        Ok(())
    }

    /// The next whole frame of what was read.
    fn next(&mut self) -> Result<Option<Frame>, WireRefusal> {
        let Some((head, rest)) = self.unread.split_first_chunk::<FRAME_HEAD_BYTES>() else {
            return Ok(None);
        };
        let (kind, length) = FrameKind::read(*head)?;
        let Some(payload) = rest.get(..length) else {
            return Ok(None);
        };
        let frame = Frame::read(kind, payload.to_vec())?;
        self.unread.drain(..FRAME_HEAD_BYTES + length);
        self.exchange.pass(End::Home, &frame)?;
        Ok(Some(frame))
    }

    /// Reads and writes, both at once, until there is a frame of the home's
    /// or nothing left to write. Dropped before it ends, it loses nothing:
    /// neither end waits for the other to stop talking.
    pub(crate) async fn turn(&mut self) -> Result<Turn, Gone> {
        loop {
            if let Some(frame) = self.next()? {
                return Ok(Turn::Took(frame));
            }
            let interest = if self.unwritten.is_empty() {
                Interest::READABLE
            } else {
                Interest::READABLE | Interest::WRITABLE
            };
            let ready = self
                .stream
                .ready(interest)
                .await
                .map_err(|_| Gone::Closed)?;
            if ready.is_readable() {
                // At most one frame that is not whole yet is held here.
                self.unread.reserve(MAX_FRAME_BYTES);
                match self.stream.try_read_buf(&mut self.unread) {
                    Ok(0) => return Err(Gone::Closed),
                    Ok(_) => {}
                    Err(why) if again(&why) => {}
                    Err(_) => return Err(Gone::Closed),
                }
            }
            if ready.is_writable() && !self.unwritten.is_empty() {
                match self.stream.try_write(&self.unwritten) {
                    Ok(written) => {
                        self.unwritten.drain(..written);
                        if self.unwritten.is_empty() {
                            return Ok(Turn::Written);
                        }
                    }
                    Err(why) if again(&why) => {}
                    Err(_) => return Err(Gone::Closed),
                }
            }
        }
    }

    /// Writes what is left once the job is answered, and waits for the home
    /// to hang up: a home still sending its body is not cut off before it
    /// has read the answer.
    pub(crate) async fn finish(mut self) {
        if self.stream.write_all(&self.unwritten).await.is_err()
            || self.stream.shutdown().await.is_err()
        {
            return;
        }
        while self.stream.readable().await.is_ok() {
            self.unread.clear();
            match self.stream.try_read_buf(&mut self.unread) {
                Ok(1..) => {}
                Err(why) if again(&why) => {}
                Ok(0) | Err(_) => return,
            }
        }
    }
}
