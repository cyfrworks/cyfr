// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `socket`: one connection to a chat platform, for as long as both ends
//! keep it (`websocket.rs` has what is said over it).

use std::collections::VecDeque;
use std::net::SocketAddr;
use std::time::Duration;

use prima::Generation;
use prima::mask::Forms;
use prima::placement::Placement;
use prima::teller::{
    Answer, Control, Flow, Frame, Held, INJECT_WITHIN_MS, Owed, RequestHead, TellerRefusal,
    Template,
};
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _, WriteHalf};
use tokio::time::{Instant, sleep_until};
use zeroize::Zeroizing;

use crate::document;
use crate::http::{self, Head, Upgraded, Wire};
use crate::log::Entry;
use crate::request::{self, Carries, Ready};
use crate::teller::{Ended, Sent, Teller, within};
use crate::websocket::{self, Guard};
use crate::wire::{Home, Turn};

/// The most one read of the platform's takes.
const READ_BYTES: usize = 16 * 1024;

/// A socket to open, as its job says it.
pub(crate) struct Socket {
    pub(crate) generation: Generation,
    pub(crate) held: Held,
    pub(crate) head: RequestHead,
    pub(crate) address: SocketAddr,
    pub(crate) message: Template,
    pub(crate) timeout_ms: u64,
}

/// Bytes on their way to the platform.
struct Going {
    bytes: Zeroizing<Vec<u8>>,
    written: usize,
    /// Whether they are the home's, which is told once they are gone.
    is_the_homes: bool,
}

type Message = Zeroizing<Vec<u8>>;

/// What the platform's side of the connection is still owed.
#[derive(Default)]
struct Side {
    going: VecDeque<Going>,
    /// Whether what was written may wait in the connection's own buffer.
    is_unflushed: bool,
    /// Whether the home ended its side, and whether nothing more goes.
    is_ending: bool,
    is_ended: bool,
}

/// One step of paying it. Dropped before it is done, it loses nothing.
enum Went {
    Wrote(usize),
    Flushed,
    /// Nothing more goes: the home ended its side, or the platform takes no
    /// more. What the platform still says is heard out, why it hung up
    /// above all.
    Ended,
}

impl Side {
    async fn step(&self, to: &mut WriteHalf<Wire>) -> Went {
        if self.is_ended {
            std::future::pending().await
        } else if let Some(next) = self.going.front() {
            match to.write(&next.bytes[next.written..]).await {
                Ok(wrote @ 1..) => Went::Wrote(wrote),
                Ok(0) | Err(_) => Went::Ended,
            }
        } else if self.is_unflushed {
            to.flush().await.map_or(Went::Ended, |()| Went::Flushed)
        } else if self.is_ending {
            let _ = to.shutdown().await;
            Went::Ended
        } else {
            std::future::pending().await
        }
    }

    /// Puts `bytes` behind what is going, if anything still goes.
    fn push(&mut self, bytes: Zeroizing<Vec<u8>>, is_the_homes: bool) {
        if !self.is_ended {
            self.going.push_back(Going {
                bytes,
                written: 0,
                is_the_homes,
            });
        }
    }

    /// Counts a step, and answers how many of the home's bytes went.
    fn went(&mut self, step: &Went) -> usize {
        match step {
            Went::Wrote(wrote) => {
                self.is_unflushed = true;
                let Some(next) = self.going.front_mut() else {
                    return 0;
                };
                next.written += wrote;
                let is_the_homes = next.is_the_homes;
                if next.written == next.bytes.len() {
                    self.going.pop_front();
                }
                if is_the_homes { *wrote } else { 0 }
            }
            Went::Flushed => {
                self.is_unflushed = false;
                0
            }
            Went::Ended => {
                self.is_ended = true;
                self.going.clear();
                0
            }
        }
    }
}

impl Teller {
    /// Every rule a socket is held to: a `send`'s, then that its token was
    /// sealed to open one, and that its message has the token's place where
    /// that is sealed to be.
    fn ready_to_open(&self, job: &Socket) -> Result<(Ready, Forms, Message), TellerRefusal> {
        let token = self.opened(job.generation, &job.held)?;
        let binding = &job.held.binding;
        if job.head.method != websocket::METHOD {
            return Err(TellerRefusal::DestinationMismatch);
        }
        let carries = Carries::Upgrade;
        let ready = request::ready(binding, &self.policy, carries, &job.head, job.address)?;
        let placement = binding.placement.as_ref();
        let placement = placement.filter(|placement| placement.takes(binding.kind));
        let member = placement.and_then(Placement::in_a_socket);
        let (member, text) = member
            .zip(token.attached())
            .ok_or(TellerRefusal::KindRefused)?;
        let message = websocket::message(&job.message, member, text)?;
        Ok((self.dialed(ready), document::forms(&[token]), message))
    }

    pub(crate) async fn socket(
        &self,
        home: &mut Home,
        job: &Socket,
        entry: &mut Entry,
        sent: &Sent,
    ) -> Result<(), Ended> {
        let (ready, mask, message) = self.ready_to_open(job)?;
        let _open = self.session()?;
        let tls = self.policy.tls();
        let goes_out = || self.goes_out(job.held.binding.home, job.generation, sent);
        let asked = async {
            let upgraded = http::upgrade(ready, &mask, &tls, &self.leave, goes_out);
            tokio::pin!(upgraded);
            loop {
                tokio::select! {
                    upgraded = &mut upgraded => return Ok::<_, Ended>(upgraded?),
                    // It has nothing to say yet, and may leave.
                    turn = home.turn() => { turn?; }
                }
            }
        };
        let Upgraded { head, open } = within(job.timeout_ms, asked).await?;
        let Head { status, headers } = head;
        entry.status = Some(status);
        home.say(Answer::Head { status, headers })?;
        let Some((stream, early)) = open else {
            home.say(Flow::End)?;
            return Ok(());
        };
        let mut guard = Guard::new(&mask);
        let early = guard.push(&early)?;
        self.relay(home, job, stream, (guard, early), message, entry)
            .await
    }

    /// Passes bytes both ways until the platform hangs up, or either end
    /// does what ends it.
    async fn relay(
        &self,
        home: &mut Home,
        job: &Socket,
        stream: Wire,
        (mut guard, mut left): (Guard<'_>, Vec<u8>),
        message: Message,
        entry: &mut Entry,
    ) -> Result<(), Ended> {
        let (mut from, mut to) = tokio::io::split(stream);
        let until = Instant::now() + Duration::from_millis(INJECT_WITHIN_MS);
        let mut message = Some(message);
        let mut side = Side::default();
        let mut owed = Owed::default();
        let mut buffer = Zeroizing::new(vec![0; READ_BYTES]);
        entry.response_bytes += left.len() as u64;
        let mut is_over = false;
        loop {
            home.say_from(&mut left)?;
            if is_over && left.is_empty() {
                home.say(Flow::End)?;
                return Ok(());
            }
            tokio::select! {
                turn = home.turn() => match turn? {
                    Turn::Took(Frame::Data(bytes)) => {
                        entry.request_bytes += bytes.len() as u64;
                        side.push(Zeroizing::new(bytes), true);
                    }
                    Turn::Took(Frame::Control(control)) => match *control {
                        Control::Flow(Flow::Inject) => {
                            let message = message.take().ok_or(TellerRefusal::Timeout)?;
                            self.admits(job.held.binding.home, job.generation)?;
                            side.push(message, false);
                        }
                        Control::Flow(Flow::End) => side.is_ending = true,
                        _ => {}
                    },
                    Turn::Written => {}
                },
                step = side.step(&mut to) => {
                    if let Some(ack) = owed.take(side.went(&step)) {
                        home.say(ack)?;
                    }
                }
                read = from.read(&mut buffer), if left.is_empty() && !is_over => {
                    // One that breaks off is over as one that ends is: what
                    // that means is the home's to say, who reads its frames.
                    let read = read.unwrap_or(0);
                    is_over = read == 0;
                    left = guard.push(&buffer[..read])?;
                    entry.response_bytes += left.len() as u64;
                }
                () = sleep_until(until), if message.is_some() => message = None,
            }
        }
    }
}
