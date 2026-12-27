// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! One kernel's socket as what it hears and what it says, and nothing of
//! how either crosses: a frame goes in, and what there is to say comes out
//! in the order it is written.

use std::collections::{BTreeMap, VecDeque};

use serde::Deserialize;

use super::sync::{
    Call, Credit, End, Ev, Framed, FromHome, FromKernel, Hello, Ready, Ret, Revoke, Sub, VERSION,
};
use super::{Caller, Made, Rejection, Seat, StubHome, not_offered, raw};

/// The most a text frame holds.
pub const FRAME_BYTES: usize = 256 * 1024;
/// The most streams one socket reads.
pub const MAX_STREAMS: usize = 64;
/// The most items a stream may be asked for ahead.
pub const MAX_CREDIT: u32 = 1_024;
/// The most that waits in the first lane before the socket is closed.
pub const MAX_SYSTEM_PENDING: usize = 32;
/// The most sockets one session has, and one chat.
pub const MAX_SOCKETS: usize = 8;
/// What a frame spells beside the item it carries, at the most.
const EV_BYTES: usize = 96;

/// The order of what waits: the first that holds something is written.
pub const LANES: [&str; 3] = ["system", "interactive", "bulk"];
const SYSTEM: usize = 0;
const INTERACTIVE: usize = 1;

/// Why a socket is closed, as its close frame says it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Closing {
    /// There is nothing more to say.
    Done = 1000,
    /// The home is closing. The kernel comes back.
    GoingAway = 1001,
    /// What came is no frame, or none that has a place here.
    Protocol = 1002,
    TooLarge = 1009,
    /// The kernel takes too little of what it is told.
    Overrun = 1013,
}

/// One thing to be written.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Saying {
    Text(String),
    Close(Closing),
}

/// What happens at a home that its sockets hear of.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Over {
    /// The session was signed out, the chat ended, or their person is let in
    /// no more.
    Ended,
    /// The session reached its own end.
    Expired,
    /// The home closes.
    Closing,
}

/// Whether an item of a stream goes in one frame.
pub fn fits(data: &str) -> bool {
    data.len() + EV_BYTES <= FRAME_BYTES
}

/// A stream that is read.
struct Reading {
    stream: String,
    lane: usize,
    /// How many items it may still be sent. The first lane counts none.
    credit: u32,
    /// The last item it was sent.
    after: u64,
}

pub struct Session<'h> {
    home: &'h StubHome,
    caller: Caller,
    is_ready: bool,
    streams: BTreeMap<u64, Reading>,
    /// Each with the stream it is an item of.
    lanes: [VecDeque<(Option<u64>, String)>; 3],
    closing: Option<Closing>,
    is_closed: bool,
    /// Its place among the home's sockets, for as long as it is one.
    seat: Option<Seat<'h>>,
}

/// What an open tincture's frame asks.
#[derive(Deserialize)]
struct Asked {
    t: String,
    id: Option<u64>,
}

impl<'h> Session<'h> {
    /// A socket of `caller`'s, who has a session when they are a person. A
    /// chat has none, and calls by its token.
    pub fn new(home: &'h StubHome, caller: Caller) -> Self {
        Self {
            home,
            caller,
            is_ready: false,
            streams: BTreeMap::new(),
            lanes: Default::default(),
            closing: None,
            is_closed: false,
            seat: None,
        }
    }

    /// Has `frame`, which is no stream's item, wait in a lane.
    pub fn say(&mut self, lane: usize, frame: &FromHome) {
        self.push(lane, None, frame);
    }

    fn push(&mut self, lane: usize, of: Option<u64>, frame: &FromHome) {
        if self.closing.is_some() {
            return;
        }
        if lane == SYSTEM && self.lanes[SYSTEM].len() >= MAX_SYSTEM_PENDING {
            return self.close(None, Closing::Overrun);
        }
        let text = frame.write();
        // Neither end sends a frame the other would not take.
        if text.len() > FRAME_BYTES {
            return self.close(None, Closing::TooLarge);
        }
        self.lanes[lane].push_back((of, text));
    }

    /// Says `last` and closes. Nothing that waited is written, and nothing is
    /// added. Only the first closing counts.
    pub fn close(&mut self, last: Option<&FromHome>, why: Closing) {
        if self.closing.is_none() {
            self.lanes.iter_mut().for_each(VecDeque::clear);
            self.lanes[SYSTEM].extend(last.map(|frame| (None, frame.write())));
            self.closing = Some(why);
        }
    }

    /// Whether it has said hello and been told so.
    pub fn is_ready(&self) -> bool {
        self.is_ready
    }

    /// Whether it closes: nothing that is heard now is heeded.
    pub fn is_over(&self) -> bool {
        self.closing.is_some()
    }

    /// The next thing to write, and none until there is another.
    pub fn take(&mut self) -> Option<Saying> {
        self.flows();
        if let Some((_, text)) = self.lanes.iter_mut().find_map(VecDeque::pop_front) {
            return Some(Saying::Text(text));
        }
        let why = self.closing.filter(|_| !self.is_closed)?;
        self.is_closed = true;
        Some(Saying::Close(why))
    }

    /// Takes what the home has for this socket: how its session stands, and
    /// each item there is room for.
    pub fn flows(&mut self) {
        let over = self.home.over();
        if let Some(over) = over.filter(|_| self.is_ready) {
            let revoke = |reason: &str| FromHome::Revoke(Revoke::of(reason.to_owned()));
            match over {
                Over::Ended => self.close(Some(&revoke("ended")), Closing::Done),
                Over::Expired => self.close(Some(&revoke("expired")), Closing::Done),
                Over::Closing => self.close(None, Closing::GoingAway),
            }
        }
        let ids: Vec<u64> = self.streams.keys().copied().collect();
        for id in ids {
            self.flow(id);
        }
    }

    fn flow(&mut self, id: u64) {
        let Some(reading) = self.streams.get_mut(&id) else {
            return;
        };
        let (lane, mut items, mut is_gap) = (reading.lane, Vec::new(), false);
        let held = self.home.held(&reading.stream);
        if held.is_revoked {
            // Nothing read by a right goes out once the right has ended.
            self.streams.remove(&id);
            self.lanes[lane].retain(|(of, _)| *of != Some(id));
            let end = End::of(id, "revoked".to_owned());
            return self.say(lane, &FromHome::End(end));
        }
        loop {
            // Room first, and only then an item: without it nothing is said.
            if lane != SYSTEM && reading.credit == 0 {
                break;
            }
            // What came after the last one it was sent may be gone since, and
            // an item may be more than a frame holds. Its reader fetches what
            // is so now, and is not sent what comes later as if it were next.
            if reading.after < held.gone {
                is_gap = true;
                break;
            }
            let Some((seq, data)) = held.after(reading.after).next() else {
                break;
            };
            if !fits(data) {
                is_gap = true;
                break;
            }
            reading.after = seq;
            reading.credit = reading.credit.saturating_sub(1);
            items.push(FromHome::Ev(Ev::of(id, seq, raw(data))));
        }
        for item in &items {
            self.push(lane, Some(id), item);
        }
        if is_gap {
            self.streams.remove(&id);
            self.say(lane, &FromHome::End(End::of(id, "gap".to_owned())));
        }
    }

    /// One frame of the kernel's.
    pub fn heard(&mut self, text: &str) {
        if text.len() > FRAME_BYTES {
            return self.close(None, Closing::TooLarge);
        }
        match (self.is_ready, FromKernel::read(text)) {
            (false, Some(FromKernel::Hello(Hello { v: VERSION, .. }))) => self.greets(),
            (true, Some(FromKernel::Sub(sub))) => self.reads(sub),
            (true, Some(FromKernel::Unsub(unsub))) => {
                self.streams.remove(&unsub.id);
                for lane in &mut self.lanes {
                    lane.retain(|(of, _)| *of != Some(unsub.id));
                }
            }
            (true, Some(FromKernel::Credit(Credit { id, n, .. }))) => {
                // One whose stream is over crossed its end on the way.
                if let Some(reading) = self.streams.get_mut(&id) {
                    reading.credit = reading.credit.saturating_add(n).min(MAX_CREDIT);
                }
            }
            (true, Some(FromKernel::Call(call))) => self.calls(&call),
            (true, Some(FromKernel::Frame(framed))) => self.carries(&framed),
            (true, Some(FromKernel::Pong(_))) => {}
            // Before a hello nothing else is heard, and it is said once.
            (_, Some(FromKernel::Hello(_)) | None) | (false, Some(_)) => {
                self.close(None, Closing::Protocol);
            }
        }
    }

    fn greets(&mut self) {
        if self.caller == Caller::Nobody {
            let revoke = FromHome::Revoke(Revoke::of("no_session".to_owned()));
            return self.close(Some(&revoke), Closing::Done);
        }
        self.seat = self.home.seat();
        if self.seat.is_none() {
            return self.close(None, Closing::Overrun);
        }
        self.is_ready = true;
        let opening = self.home.opening();
        let (session, expires, app) = match self.caller {
            Caller::Person => (
                Some(opening.session_id),
                Some(opening.session_expires),
                Some(opening.app),
            ),
            _ => (None, None, None),
        };
        let ready = Ready::of(
            opening.activation,
            opening.catalog,
            opening.release,
            session,
            expires,
            app,
        );
        self.say(SYSTEM, &FromHome::Ready(ready));
    }

    fn calls(&mut self, call: &Call) {
        let made = Made {
            name: &call.op,
            args: call.args.get(),
            idem: Some(&call.idem),
            confirmation: call.confirmation.as_deref(),
        };
        let called = match self.home.takes_by_a_socket(&call.op) {
            true => self.home.call(self.caller, &made),
            false => Err(not_offered()),
        };
        let (ok, refusal) = match called {
            Ok(answer) => (Some(raw(&answer)), None),
            Err(why) => (None, Some(why)),
        };
        let mut ret = FromHome::Ret(Ret::of(call.id, ok, refusal));
        if ret.write().len() > FRAME_BYTES {
            let why = Rejection::new(
                "internal",
                "surface",
                "answer_too_large",
                "The answer is more than one frame holds.",
            );
            ret = FromHome::Ret(Ret::of(call.id, None, Some(why)));
        }
        self.say(SYSTEM, &ret);
    }

    fn reads(&mut self, sub: Sub) {
        // Its numbers are its own to give, once each.
        if self.streams.contains_key(&sub.id) {
            return self.close(None, Closing::Protocol);
        }
        let ends = |reason: &str| FromHome::End(End::of(sub.id, reason.to_owned()));
        if self.streams.len() >= MAX_STREAMS {
            return self.say(INTERACTIVE, &ends("too_many"));
        }
        let opened = self.home.open(self.caller, &sub.stream, sub.args.get());
        let Ok(lane) = opened else {
            return self.say(INTERACTIVE, &ends("refused"));
        };
        let gone = self.home.held(&sub.stream).gone;
        let after = sub.cursor.map_or(gone, |place| place.0);
        if after < gone {
            // Its reader starts from what is so now.
            return self.say(INTERACTIVE, &ends("gap"));
        }
        let reading = Reading {
            stream: sub.stream,
            lane: LANES.iter().position(|it| *it == lane).unwrap_or(SYSTEM),
            credit: sub.credit.unwrap_or(0).min(MAX_CREDIT),
            after,
        };
        self.streams.insert(sub.id, reading);
    }

    /// Answers what an open tincture's frame asks with what the home was
    /// given to answer, or with a run that returned nothing. Whoever has no
    /// session opened none.
    fn carries(&mut self, framed: &Framed) {
        let asked = serde_json::from_str::<Asked>(framed.msg.get()).ok();
        let Some(Asked { id: Some(id), .. }) = asked.filter(|asked| asked.t == "invoke") else {
            return;
        };
        let nothing = || vec![format!(r#"{{"t":"result","id":{id},"ok":null}}"#)];
        let hears = if self.caller == Caller::Person {
            self.home.frame_hears().unwrap_or_else(nothing)
        } else {
            let why = Rejection::new(
                "not_found",
                "surface",
                "frame_not_found",
                "There is no such frame.",
            );
            let why = serde_json::to_string(&why).unwrap_or_default();
            vec![format!(r#"{{"t":"result","id":{id},"refusal":{why}}}"#)]
        };
        for msg in hears {
            let framed = Framed::of(framed.frame_id.clone(), raw(&msg));
            self.say(INTERACTIVE, &FromHome::Frame(framed));
        }
    }
}
