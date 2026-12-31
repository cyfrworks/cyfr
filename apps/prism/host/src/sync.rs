// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! One home's `/sync` as the host holds it: calls and their answers,
//! streams with their credit and cursors, and the agreement every
//! connection begins with.
//!
//! It is rules alone. What happens to the socket is told to it, and what is
//! to be done is its answer (`Out`), in order.
//!
//! **Nothing is sent before the two agree.** Each `ready`, the first and
//! every one after a reconnect, is checked in one order: the frame is whole,
//! its `catalog` is the host's own, and its session is held against the one
//! before. Only then are the cards' lane opened, waiting calls repeated, the
//! other streams resumed, and the HTTP door used. A home on another catalog
//! is left in `mismatch` with its socket closed.
//!
//! **Lane 0 is first in, first out**, so a card waits behind every answer
//! that is there before it. A home closes a socket whose lane 0 holds a
//! 33rd frame. At most `MAX_CALLS` calls therefore wait for their answer on
//! a socket at once, the host's own going first of those that wait here.

pub mod frame;

use std::collections::BTreeMap;
use std::sync::Arc;

use prima::op::{IdempotencyKey, Lane, Replay};
use prima::{Activation, CardId, SessionId};
use semver::Version;

use crate::catalog::Catalog;
use crate::outside::{Draw, Millis, Retry, Steady};
use crate::refusals::Fault;
use crate::release::is_one;
use crate::wire::{Raw, Text};
use frame::{Answer, FromHome, MAX_FRAME_BYTES, Ready, ToHome};

/// The most calls of a home that wait for their answer on `/sync`.
pub const MAX_CALLS: usize = 8;

/// The frames a home lets wait in lane 0 before it closes the socket.
#[cfg(test)]
const LANE_0_FRAMES: usize = 32;

/// How long nothing may come before the socket is taken for gone.
pub const SILENCE_MS: Millis = 10_000;

/// The most credit a stream has at once.
pub const MAX_CREDIT: u32 = 1_024;

/// Reasons of an end that are the host's own.
pub const SESSION: &str = "session";
pub const ACTIVATION_CHANGED: &str = "activation_changed";
pub const GAP: &str = "gap";
pub const REFUSED: &str = "refused";

/// How a home stands with this host.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum State {
    Live,
    Lost,
    Locked,
    /// What keeps the device's key is locked, and the device is not.
    KeyLocked,
    Mismatch,
    SignedOut,
}

impl State {
    pub const fn name(self) -> &'static str {
        match self {
            Self::Live => "live",
            Self::Lost => "lost",
            Self::Locked => "locked",
            Self::KeyLocked => "key_locked",
            Self::Mismatch => "mismatch",
            Self::SignedOut => "signed_out",
        }
    }
}

/// Who asked, and the number they know their request by.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Owner {
    Host(u64),
    App(u64),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Call {
    pub op: String,
    pub args: Raw,
    pub idem: IdempotencyKey,
    /// The card its person signed for it.
    pub confirmation: Option<CardId>,
}

/// A stream to be read, from after `cursor` where there is one.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Reading {
    pub stream: String,
    pub args: Raw,
    pub cursor: Option<u64>,
    pub credit: u32,
}

/// Which of the two is to be updated.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Older {
    Host,
    Home,
    /// Their releases do not say.
    Unknown,
}

/// What is to be done, in the order given.
#[derive(Debug, Clone, PartialEq)]
pub enum Out {
    /// Opens a socket to the home, under the session.
    Dial,
    Send(Text),
    Close,
    /// Makes a call at the HTTP door. `Sync::posted` is told what it came
    /// to, by `number`.
    Post {
        number: u64,
        call: Call,
    },
    /// Gives the post of this number up: nobody waits for its answer.
    GiveUp {
        number: u64,
    },
    /// How the home stands now.
    State(State),
    Answer {
        to: Owner,
        answer: Answer,
    },
    Item {
        to: Owner,
        seq: u64,
        data: Raw,
    },
    End {
        to: Owner,
        reason: String,
    },
    /// The session ended before a call was answered. It can be made under
    /// another session as it was, unless it is made `once`.
    Unanswered {
        to: Owner,
        call: Call,
        /// It was on its way.
        may_be_done: bool,
        once: bool,
    },
    /// Another opening of the same home, under the same session.
    Activation(Activation),
    /// Another session: what the one before it began is over, and ends next.
    SessionChanged,
    /// The two agree, and everything that waited has been sent.
    Agreed,
    /// The two are on different catalogs.
    Mismatch(Older),
    /// The session is over, or there is none. What it began ends next, and
    /// the home is dialed again once it is started under another.
    Revoked,
}

struct Asked {
    /// None once whoever asked is gone.
    owner: Option<Owner>,
    call: Call,
    /// It is made once at the most, and is not sent again where its answer is
    /// lost.
    once: bool,
    /// The home does something for it: one that is signed for and names no card
    /// only asks for one.
    does: bool,
    sent: bool,
    /// It was sent, over this line or one that fell.
    left: bool,
    http: bool,
}

impl Asked {
    fn may_be_done(&self) -> bool {
        self.left && self.does
    }
}

struct Stream {
    owner: Owner,
    lane: Lane,
    reading: Reading,
}

enum Link {
    /// Nothing is dialed until it is started.
    Off,
    Waiting {
        until: Steady,
    },
    Open {
        heard: Steady,
        agreed: Option<Steady>,
    },
}

pub struct Sync {
    catalog: Catalog,
    release: Version,
    draw: Arc<dyn Draw>,
    link: Link,
    state: State,
    activation: Option<Activation>,
    session: Option<SessionId>,
    next: u64,
    calls: BTreeMap<u64, Asked>,
    streams: BTreeMap<u64, Stream>,
    retry: Retry,
    /// Which release the home last said it is.
    of: Option<Version>,
}

impl Sync {
    pub fn new(catalog: Catalog, release: Version, draw: Arc<dyn Draw>) -> Self {
        Self {
            catalog,
            release,
            draw,
            link: Link::Off,
            state: State::Lost,
            activation: None,
            session: None,
            next: 1,
            calls: BTreeMap::new(),
            streams: BTreeMap::new(),
            retry: Retry::default(),
            of: None,
        }
    }

    /// Which release the home is, as it said last. None before it said so,
    /// and of a build of no release.
    pub fn home_release(&self) -> Option<&Version> {
        self.of.as_ref()
    }

    pub fn state(&self) -> State {
        self.state
    }

    /// The home's opening, as its last `ready` named it.
    pub fn activation(&self) -> Option<Activation> {
        self.activation
    }

    pub fn session(&self) -> Option<SessionId> {
        self.session
    }

    /// Whether the connection there is has agreed.
    pub fn is_agreed(&self) -> bool {
        matches!(
            self.link,
            Link::Open {
                agreed: Some(_),
                ..
            }
        )
    }

    /// Dials, under a session the host holds. One is kept open from here
    /// until the session is over or the two do not agree.
    pub fn start(&mut self, now: Steady) -> Vec<Out> {
        if matches!(self.link, Link::Off) {
            self.dial(now)
        } else {
            Vec::new()
        }
    }

    /// Ends the connection and everything asked over it. The home stands as
    /// `state` from then on.
    pub fn stop(&mut self, state: State) -> Vec<Out> {
        let mut out = self.hang_up();
        self.over(&mut out);
        self.enter(state, &mut out);
        out
    }

    /// The system says that the network, or the app, is back. A home that is
    /// waited for is dialed now, and one that did not agree is asked again.
    pub fn wake(&mut self, now: Steady) -> Vec<Out> {
        match self.link {
            Link::Waiting { .. } => self.dial(now),
            Link::Off if self.state == State::Mismatch => self.dial(now),
            Link::Off | Link::Open { .. } => Vec::new(),
        }
    }

    fn dial(&mut self, now: Steady) -> Vec<Out> {
        // One that never opens is given up as one that fell silent is.
        self.link = Link::Open {
            heard: now,
            agreed: None,
        };
        vec![Out::Dial]
    }

    /// The socket is open.
    pub fn opened(&mut self, now: Steady) -> Vec<Out> {
        let Link::Open { heard, .. } = &mut self.link else {
            return Vec::new();
        };
        *heard = now;
        vec![Out::Send(Text(ToHome::hello(self.activation).write()))]
    }

    /// The socket closed.
    pub fn closed(&mut self, now: Steady) -> Vec<Out> {
        match self.link {
            Link::Open { .. } => self.lost(now),
            Link::Off | Link::Waiting { .. } => Vec::new(),
        }
    }

    /// When `tick` has something to do, if nothing happens before.
    pub fn due(&self) -> Option<Steady> {
        match self.link {
            Link::Off => None,
            Link::Waiting { until } => Some(until),
            Link::Open { heard, .. } => Some(heard + SILENCE_MS),
        }
    }

    pub fn tick(&mut self, now: Steady) -> Vec<Out> {
        match self.link {
            Link::Waiting { until } if now >= until => self.dial(now),
            Link::Open { heard, .. } if now >= heard + SILENCE_MS => {
                let mut out = vec![Out::Close];
                out.extend(self.lost(now));
                out
            }
            Link::Off | Link::Waiting { .. } | Link::Open { .. } => Vec::new(),
        }
    }

    fn lost(&mut self, now: Steady) -> Vec<Out> {
        let mut out = Vec::new();
        if let Link::Open { agreed, .. } = self.link {
            // Only a connection that held is a reason to come back quickly.
            if agreed.is_some_and(|agreed| now >= agreed + SILENCE_MS) {
                self.retry.reset();
            }
        }
        let wait = self.retry.next(&*self.draw);
        self.link = Link::Waiting { until: now + wait };
        self.unanswered(&mut out);
        self.enter(State::Lost, &mut out);
        out
    }

    /// The home is lost, and with it the answers to what was sent, at the HTTP
    /// door too: a connection that leads nowhere does not say so. A call that
    /// is made once is over, and any other waits to be repeated.
    fn unanswered(&mut self, out: &mut Vec<Out>) {
        self.gives_up(out);
        let mut over = Vec::new();
        for (number, asked) in &mut self.calls {
            if std::mem::take(&mut asked.sent) && (asked.owner.is_none() || asked.once) {
                over.push(*number);
            }
        }
        for number in over {
            self.answered(number, Err(Fault::Uncertain.rejection()), out);
        }
    }

    /// Gives up every post that is on its way.
    fn gives_up(&self, out: &mut Vec<Out>) {
        let posts = self.calls.iter().filter(|(_, it)| it.sent && it.http);
        out.extend(posts.map(|(number, _)| Out::GiveUp { number: *number }));
    }

    fn enter(&mut self, state: State, out: &mut Vec<Out>) {
        if self.state != state {
            self.state = state;
            out.push(Out::State(state));
        }
    }

    fn hang_up(&mut self) -> Vec<Out> {
        let open = matches!(self.link, Link::Open { .. });
        self.link = Link::Off;
        if open { vec![Out::Close] } else { Vec::new() }
    }

    /// Ends what the session began.
    fn over(&mut self, out: &mut Vec<Out>) {
        self.session = None;
        for (_, stream) in std::mem::take(&mut self.streams) {
            out.push(Out::End {
                to: stream.owner,
                reason: SESSION.to_owned(),
            });
        }
        self.gives_up(out);
        for (_, asked) in std::mem::take(&mut self.calls) {
            if let Some(to) = asked.owner {
                out.push(Out::Unanswered {
                    to,
                    may_be_done: asked.may_be_done(),
                    once: asked.once,
                    call: asked.call,
                });
            }
        }
    }

    fn answered(&mut self, number: u64, answer: Answer, out: &mut Vec<Out>) {
        if let Some(Asked {
            owner: Some(to), ..
        }) = self.calls.remove(&number)
        {
            out.push(Out::Answer { to, answer });
        }
    }

    /// Makes a call of an operation the catalog has, over the door it goes
    /// by. One whose frame would pass `MAX_FRAME_BYTES` goes over HTTP.
    pub fn call(&mut self, owner: Owner, call: Call) -> Vec<Out> {
        if self.state == State::Mismatch {
            let answer = Err(Fault::CatalogMismatch.rejection());
            return vec![Out::Answer { to: owner, answer }];
        }
        let number = self.number();
        let declared = self.catalog.operation(&call.op);
        // What is signed for the home does once by its card, and says so of a
        // second call: that is made again as any other.
        let once = declared.is_none_or(|it| it.replay == Replay::Never && !it.signed);
        let http = declared.is_some_and(|it| it.http)
            || Self::frame(number, &call).len() > MAX_FRAME_BYTES;
        let does = call.confirmation.is_some() || declared.is_none_or(|it| !it.signed);
        let asked = Asked {
            owner: Some(owner),
            call,
            once,
            does,
            sent: false,
            left: false,
            http,
        };
        self.calls.insert(number, asked);
        let mut out = Vec::new();
        self.pump(&mut out);
        out
    }

    fn number(&mut self) -> u64 {
        let number = self.next;
        self.next += 1;
        number
    }

    fn frame(id: u64, call: &Call) -> String {
        let frame = ToHome::Call {
            id,
            op: &call.op,
            args: &call.args,
            idem: call.idem.as_str(),
            confirmation: call.confirmation,
        };
        frame.write()
    }

    /// Sends what waits and has room: the host's own calls first, and each
    /// side's in the order they were made.
    fn pump(&mut self, out: &mut Vec<Out>) {
        if !self.is_agreed() {
            return;
        }
        let on_the_socket = |asked: &&mut Asked| asked.sent && !asked.http;
        let mut room = MAX_CALLS - self.calls.values_mut().filter(on_the_socket).count();
        let is_hosts = |asked: &Asked| matches!(asked.owner, Some(Owner::Host(_)));
        for hosts in [true, false] {
            for (number, asked) in &mut self.calls {
                if asked.sent || is_hosts(asked) != hosts {
                    continue;
                }
                if asked.http {
                    (asked.sent, asked.left) = (true, true);
                    out.push(Out::Post {
                        number: *number,
                        call: asked.call.clone(),
                    });
                } else if room > 0 {
                    room -= 1;
                    (asked.sent, asked.left) = (true, true);
                    out.push(Out::Send(Text(Self::frame(*number, &asked.call))));
                }
            }
        }
    }

    /// What a call at the HTTP door came to, or none when no answer came.
    pub fn posted(&mut self, number: u64, answer: Option<Answer>) -> Vec<Out> {
        let mut out = Vec::new();
        self.answered(
            number,
            answer.unwrap_or_else(|| Err(Fault::Uncertain.rejection())),
            &mut out,
        );
        out
    }

    /// Opens a stream of `lane`.
    pub fn sub(&mut self, owner: Owner, lane: Lane, reading: Reading) -> Vec<Out> {
        let number = self.number();
        let reading = Reading {
            credit: reading.credit.min(MAX_CREDIT),
            ..reading
        };
        let stream = Stream {
            owner,
            lane,
            reading,
        };
        let frame = stream.frame(number);
        if frame.len() > MAX_FRAME_BYTES {
            let reason = REFUSED.to_owned();
            return vec![Out::End { to: owner, reason }];
        }
        self.streams.insert(number, stream);
        if self.is_agreed() {
            vec![Out::Send(Text(frame))]
        } else {
            Vec::new()
        }
    }

    fn stream_of(&self, owner: Owner) -> Option<u64> {
        let mut held = self.streams.iter();
        held.find_map(|(number, stream)| (stream.owner == owner).then_some(*number))
    }

    pub fn unsub(&mut self, owner: Owner) -> Vec<Out> {
        let Some(id) = self.stream_of(owner) else {
            return Vec::new();
        };
        self.streams.remove(&id);
        if self.is_agreed() {
            vec![Out::Send(Text(ToHome::Unsub { id }.write()))]
        } else {
            Vec::new()
        }
    }

    /// Room for `more` items of a stream, up to the most it has: the home is
    /// told of no more than is counted here.
    pub fn credit(&mut self, owner: Owner, more: u32) -> Vec<Out> {
        let Some(id) = self.stream_of(owner) else {
            return Vec::new();
        };
        let agreed = self.is_agreed();
        match self.streams.get_mut(&id) {
            Some(stream) if stream.lane != Lane::System => {
                let n = more.min(MAX_CREDIT - stream.reading.credit);
                stream.reading.credit += n;
                if agreed && n > 0 {
                    vec![Out::Send(Text(ToHome::Credit { id, n }.write()))]
                } else {
                    Vec::new()
                }
            }
            Some(_) | None => Vec::new(),
        }
    }

    /// Forgets the application: its streams are read no more, and nobody
    /// hears what its calls come to. A call that was sent keeps its place
    /// until the home answers it.
    pub fn drop_app(&mut self) -> Vec<Out> {
        let is_apps = |owner: Owner| matches!(owner, Owner::App(_));
        let streams: Vec<Owner> = self.streams.values().map(|it| it.owner).collect();
        let mut out = Vec::new();
        for owner in streams.into_iter().filter(|owner| is_apps(*owner)) {
            out.extend(self.unsub(owner));
        }
        for asked in self.calls.values_mut() {
            if asked.owner.is_some_and(is_apps) {
                asked.owner = None;
            }
        }
        self.calls
            .retain(|_, asked| asked.owner.is_some() || asked.sent);
        out
    }

    /// Whoever made the call of `owner` wants it no more. One that is not on its
    /// way is never sent, and nobody hears what any other comes to. Answers
    /// whether it may have been done.
    pub fn take_back(&mut self, owner: Owner) -> bool {
        let mut calls = self.calls.values_mut();
        let Some(asked) = calls.find(|it| it.owner == Some(owner)) else {
            return false;
        };
        asked.owner = None;
        let may_be_done = asked.may_be_done();
        self.calls
            .retain(|_, asked| asked.owner.is_some() || asked.sent);
        may_be_done
    }

    /// Whether the call of `owner` was on its way, over this line or one that
    /// fell, and so may have been done.
    pub fn may_be_done(&self, owner: Owner) -> bool {
        let mut calls = self.calls.values();
        calls.any(|it| it.owner == Some(owner) && it.may_be_done())
    }

    /// What the socket brought.
    pub fn text(&mut self, text: &str, now: Steady) -> Vec<Out> {
        let Link::Open { heard, agreed } = &mut self.link else {
            return Vec::new();
        };
        *heard = now;
        let agreed = agreed.is_some();
        match FromHome::read(text) {
            Some(FromHome::Ready(ready)) => self.ready(ready, now),
            Some(FromHome::Revoke { .. }) => self.revoked(),
            Some(FromHome::Ping) => vec![Out::Send(Text(ToHome::Pong {}.write()))],
            Some(FromHome::Ev { id, seq, data }) if agreed => self.item(id, seq, data),
            Some(FromHome::End { id, reason }) if agreed => {
                let ended = self.streams.remove(&id);
                let end = |stream: Stream| Out::End {
                    to: stream.owner,
                    reason,
                };
                ended.map(end).into_iter().collect()
            }
            Some(FromHome::Ret { id, answer }) if agreed => {
                let mut out = Vec::new();
                self.answered(id, answer, &mut out);
                self.pump(&mut out);
                out
            }
            // Before the two agree a home has nothing to say to anyone.
            Some(FromHome::Ev { .. } | FromHome::End { .. } | FromHome::Ret { .. }) | None => {
                Vec::new()
            }
        }
    }

    fn item(&mut self, id: u64, seq: u64, data: Raw) -> Vec<Out> {
        let Some(stream) = self.streams.get_mut(&id) else {
            return Vec::new();
        };
        let to = stream.owner;
        if stream.lane != Lane::System {
            let Some(left) = stream.reading.credit.checked_sub(1) else {
                // The home sends against credit alone. What comes past it is
                // not the stream as it was asked for.
                let mut out = self.unsub(to);
                let reason = GAP.to_owned();
                out.push(Out::End { to, reason });
                return out;
            };
            stream.reading.credit = left;
        }
        stream.reading.cursor = Some(seq);
        vec![Out::Item { to, seq, data }]
    }

    fn ready(&mut self, ready: Ready, now: Steady) -> Vec<Out> {
        let of = ready.release.as_deref().map(Version::parse);
        self.of = of.and_then(Result::ok).filter(is_one);
        if !self.catalog.agrees(ready.catalog) {
            return self.disagree();
        }
        // A home names no session to whoever has none here.
        let Some(session) = ready.session else {
            return self.revoked();
        };
        // One that names no release is not whole, and is passed over.
        if ready.release.is_none() {
            return Vec::new();
        }
        let mut out = Vec::new();
        if self.session.is_some_and(|before| before != session.id) {
            out.push(Out::SessionChanged);
            self.over(&mut out);
        }
        self.session = Some(session.id);
        let restarted = self
            .activation
            .is_some_and(|before| before != ready.activation);
        let first = self.activation.is_none();
        self.activation = Some(ready.activation);
        if restarted {
            self.restarted(&mut out);
        }
        if restarted || first {
            out.push(Out::Activation(ready.activation));
        }
        if let Link::Open { agreed, .. } = &mut self.link {
            *agreed = Some(now);
        }
        self.enter(State::Live, &mut out);
        self.resume(|lane| lane == Lane::System, &mut out);
        self.pump(&mut out);
        self.resume(|lane| lane != Lane::System, &mut out);
        out.push(Out::Agreed);
        out
    }

    /// The home was opened again. Its cursors name places of another
    /// opening: the cards are read from the start, and any other stream
    /// ends.
    fn restarted(&mut self, out: &mut Vec<Out>) {
        self.streams.retain(|_, stream| {
            if stream.lane == Lane::System {
                stream.reading.cursor = None;
                return true;
            }
            out.push(Out::End {
                to: stream.owner,
                reason: ACTIVATION_CHANGED.to_owned(),
            });
            false
        });
    }

    fn resume(&self, of: impl Fn(Lane) -> bool, out: &mut Vec<Out>) {
        let held = self.streams.iter().filter(|(_, stream)| of(stream.lane));
        out.extend(held.map(|(number, stream)| Out::Send(Text(stream.frame(*number)))));
    }

    /// The home is on another catalog, or does not say which it is on.
    fn disagree(&mut self) -> Vec<Out> {
        // A build of no release says nothing of its age.
        let both = self.of.as_ref().filter(|_| is_one(&self.release));
        let older = match both.map(|home| home.cmp_precedence(&self.release)) {
            Some(std::cmp::Ordering::Less) => Older::Home,
            Some(std::cmp::Ordering::Greater) => Older::Host,
            Some(std::cmp::Ordering::Equal) | None => Older::Unknown,
        };
        let mut out = self.hang_up();
        self.unanswered(&mut out);
        for (_, stream) in std::mem::take(&mut self.streams) {
            // The host's own are opened again by whoever starts it anew.
            out.push(Out::End {
                to: stream.owner,
                reason: Fault::CatalogMismatch.reason().to_owned(),
            });
        }
        for number in self.calls.keys().copied().collect::<Vec<_>>() {
            self.answered(number, Err(Fault::CatalogMismatch.rejection()), &mut out);
        }
        self.enter(State::Mismatch, &mut out);
        out.push(Out::Mismatch(older));
        out
    }

    fn revoked(&mut self) -> Vec<Out> {
        let mut out = self.hang_up();
        out.push(Out::Revoked);
        self.over(&mut out);
        self.enter(State::Lost, &mut out);
        out
    }
}

impl Stream {
    fn frame(&self, id: u64) -> String {
        let counted = self.lane != Lane::System;
        let frame = ToHome::Sub {
            id,
            stream: &self.reading.stream,
            args: &self.reading.args,
            cursor: self.reading.cursor,
            credit: counted.then_some(self.reading.credit),
        };
        frame.write()
    }
}

#[cfg(test)]
mod tests;
