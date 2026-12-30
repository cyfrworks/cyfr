// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is under way between the home and one driver.
//!
//! A request runs once: it is written once, and what was lost of its answer
//! is asked for again by its chunks and never by the request. The driver
//! keeps one chunk on its way at a time, and sends the next once the home
//! says that it holds the last. A page's call is answered once, and only
//! while the page that made it stands. The browser's screen is one
//! connection at a time, whose bytes go both ways in order, a few messages
//! on their way each way: one with a piece missing is none, and ends.
//!
//! Whoever drives it hands `take` whatever the session's output is, writes
//! what it answers to its input, and passes `heard` on.

use std::collections::{BTreeMap, BTreeSet};

use prima::json::{self, Members, Value};

use super::frame::Decoder;
use super::message::{
    Act, Asked, Bytes, Chunk, DrawnId, FromDriver, Hello, Numbered, Op, Request, Response,
    RunEvent, Size, Tabs, ToDriver,
};
use super::put::{Frames, Put};
use super::{MAX_RESPONSE, MAX_TO_HOST, MAX_VALUES, SCREEN_IN_FLIGHT, SCREEN_PART_BYTES, VERSION};
use crate::locus::members::{Typed, unsaid};

/// The most messages of the screen on their way to whoever sees it, which
/// the home keeps none of.
const TO_VIEWER: u64 = 64;

/// The page's own box as the driver names one that refused an action.
const BOX: &str = "dialog";

/// What one window of the browser is asked for.
pub(crate) enum Ask {
    /// An action of Aqua's, with its tool's arguments.
    Act(Act, Members),
    /// Shows this page.
    Page(Put),
    /// Makes the window again of the tabs it was told with, Aqua's showing
    /// the page it is handed.
    Restore(Tabs, Option<Put>),
    /// Shows a person the screen. The request's id names the connection
    /// from now on, and the one that stood is over.
    Screen(Size),
    PutAway,
}

/// Why nothing was asked.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum NotAsked {
    /// The browser has not said hello, or is over.
    NotReady,
    /// The request is larger than the driver takes.
    TooLarge,
}

/// A request, and the frames it is written as.
pub(crate) struct Sent {
    pub(crate) id: u64,
    pub(crate) frames: Frames,
}

/// Why a page's call was sent nothing, or a person's bytes were not.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum NotSent {
    /// The call, or the connection, is over.
    Ended,
    /// It is larger than the driver takes. A call is still to be answered.
    TooLarge,
    /// As many are on their way as may be.
    Full,
}

/// Why a request came to no answer of the browser's.
#[derive(Clone, PartialEq)]
pub(crate) enum Failed {
    /// The browser refused it, in a sentence for a person.
    Refused { code: String, message: String },
    /// A box the page shows stands in the way: `words` are the page's.
    Box {
        message: String,
        kind: String,
        words: String,
    },
    /// Its answer is lost or does not read. It may have been done.
    Lost,
    /// Its answer is larger than the home keeps. It was done.
    TooLarge,
}

/// What came of what the driver said.
#[derive(Clone, PartialEq)]
pub(crate) enum Heard {
    /// The browser runs.
    Ready,
    /// It does not, as this sentence says to a person.
    NotStarted(String),
    /// The driver is of another version than this home's.
    OtherVersion,
    Answered {
        id: u64,
        answer: Result<Members, Failed>,
    },
    /// The threads whose windows stand, all of them.
    Windows(Vec<String>),
    /// What a window is to be made again of, should it go. A window that is
    /// closed on purpose is told as holding none, before it goes.
    Tabs(Tabs),
    /// A page the home put makes a call, which is held until `respond`.
    Called {
        call: u64,
        win: String,
        /// The request that put the page.
        put: u64,
        body: Vec<u8>,
    },
    /// A call the home does not take: of no page it put there, or one that
    /// does not read. It is to be answered with a refusal.
    CalledAmiss { call: u64, reads: bool },
    /// The driver gave a call up: nobody waits for its answer.
    CallEnded(u64),
    /// The next bytes of the screen, `messages` so far.
    DrawnId {
        id: u64,
        messages: u64,
        bytes: Vec<u8>,
    },
    /// The screen took so many of the messages it was sent.
    ScreenTook { id: u64, messages: u64 },
    /// The screen's connection is over.
    ScreenEnded(u64),
    /// The browser has ended, and wrote what it holds.
    Bye,
}

unsaid!(Ask, Failed, Heard);

/// What is to be written, and what was heard, each in its order.
#[derive(Default)]
pub(crate) struct Taken {
    pub(crate) write: Vec<Vec<u8>>,
    pub(crate) heard: Vec<Heard>,
}

impl Taken {
    /// The home's own controls all fit a frame.
    fn say(&mut self, message: &ToDriver) {
        self.write.extend(message.frame());
    }

    fn answered(&mut self, id: u64, answer: Result<Members, Failed>) {
        self.heard.push(Heard::Answered { id, answer });
    }
}

/// What a driver that is gone leaves with no answer.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub(crate) struct Cut {
    /// The requests. Each may have been done, and none is asked again.
    pub(crate) requests: Vec<u64>,
    /// The page calls. Their pages are gone with the browser.
    pub(crate) calls: Vec<u64>,
    pub(crate) screen: Option<u64>,
}

/// A request that waits for its answer.
struct Waiting {
    win: String,
    /// Whether it puts a page, whose documents may call before the answer.
    puts: bool,
    /// The unbroken run of its answer's chunks, from the first on.
    text: Vec<u8>,
    chunks: u64,
    of: Option<u64>,
}

/// The one connection to the browser's screen.
struct Screen {
    id: u64,
    /// How many messages of the screen's came, the driver was told of, and
    /// whoever sees it took.
    came: u64,
    told: u64,
    seen: u64,
    /// How many were sent to the screen, and it took.
    sent: u64,
    took: u64,
}

enum State {
    Starting,
    Ready,
    Over,
}

/// One driver's session.
pub(crate) struct Flight {
    state: State,
    decoder: Decoder,
    next: u64,
    waiting: BTreeMap<u64, Waiting>,
    /// The put each window shows, by the request that put it.
    shown: BTreeMap<u64, String>,
    calls: BTreeSet<u64>,
    screen: Option<Screen>,
}

impl Flight {
    /// A driver that was just started. It speaks first.
    pub(crate) fn begun() -> Self {
        Self {
            state: State::Starting,
            decoder: Decoder::new(MAX_TO_HOST),
            next: 1,
            waiting: BTreeMap::new(),
            shown: BTreeMap::new(),
            calls: BTreeSet::new(),
            screen: None,
        }
    }

    /// Takes the next bytes of the driver's output.
    pub(crate) fn take(&mut self, output: &[u8]) -> Taken {
        let mut taken = Taken::default();
        self.read(output, &mut taken);
        taken
    }

    /// Takes the end of the driver's output in place of what comes next:
    /// something before it is lost. What is missing of each answer is asked
    /// for, and which windows stand. The screen's connection is over.
    pub(crate) fn take_tail(&mut self, tail: &[u8]) -> Taken {
        let mut taken = Taken::default();
        self.decoder.restart();
        self.end_screen(&mut taken);
        self.read(tail, &mut taken);
        if matches!(self.state, State::Ready) {
            for (id, waiting) in &self.waiting {
                taken.say(&ToDriver::Again(Numbered {
                    id: *id,
                    seq: waiting.chunks,
                }));
            }
            taken.say(&ToDriver::Which);
        }
        taken
    }

    fn read(&mut self, output: &[u8], taken: &mut Taken) {
        for body in self.decoder.feed(output) {
            if let Some(message) = FromDriver::read(&body) {
                self.heard(message, taken);
            }
        }
        self.tell_screen(taken);
    }

    fn heard(&mut self, message: FromDriver, taken: &mut Taken) {
        let is_first = matches!(message, FromDriver::Hello(_));
        match self.state {
            State::Starting if is_first => {}
            State::Ready if !is_first => {}
            State::Starting | State::Ready | State::Over => return,
        }
        match message {
            FromDriver::Hello(hello) => self.hello(hello, taken),
            FromDriver::Chunk(chunk) => self.chunk(chunk, taken),
            FromDriver::Gone(id) => {
                if self.waiting.remove(&id).is_some() {
                    self.failed(id, Failed::Lost, taken);
                }
            }
            FromDriver::DrawnId(drawn) => self.drawn(drawn, taken),
            FromDriver::ScreenTook(took) => self.screen_took(took, taken),
            FromDriver::ScreenEnded(id) => {
                if self.screen.take_if(|screen| screen.id == id).is_some() {
                    taken.heard.push(Heard::ScreenEnded(id));
                }
            }
            FromDriver::Called(id, asked) => self.called(id, asked, taken),
            FromDriver::CallEnded(id) => {
                if self.calls.remove(&id) {
                    taken.heard.push(Heard::CallEnded(id));
                }
            }
            FromDriver::Windows(names) => {
                self.shown.retain(|_, win| names.contains(win));
                taken.heard.push(Heard::Windows(names));
            }
            FromDriver::Tabs(tabs) => taken.heard.push(Heard::Tabs(tabs)),
            FromDriver::Bye => {
                self.state = State::Over;
                taken.heard.push(Heard::Bye);
            }
        }
    }

    fn hello(&mut self, hello: Hello, taken: &mut Taken) {
        let (state, heard) = match hello.error {
            _ if hello.version != VERSION => (State::Over, Heard::OtherVersion),
            Some(sentence) => (State::Over, Heard::NotStarted(sentence)),
            None => (State::Ready, Heard::Ready),
        };
        self.state = state;
        taken.heard.push(heard);
    }

    /// Asks `ask` of the window `win`, that of the thread it is named by.
    /// From now on its answer is waited for: where none of the frames was
    /// written after all, `forget` lets it go.
    pub(crate) fn ask(&mut self, win: String, ask: Ask) -> Result<Sent, NotAsked> {
        if !matches!(self.state, State::Ready) {
            return Err(NotAsked::NotReady);
        }
        let (op, mut args, put) = match ask {
            Ask::Act(act, args) => (act.op(), args, None),
            Ask::Page(put) => (Op::Page, Members::new(), Some(put)),
            Ask::Restore(tabs, put) => {
                let args = [
                    ("tabs".to_owned(), tabs.tabs.write()),
                    ("front".to_owned(), tabs.front.into()),
                ];
                (Op::Restore, args.into(), put)
            }
            Ask::Screen(size) => {
                let size = [
                    ("width".to_owned(), size.width.into()),
                    ("height".to_owned(), size.height.into()),
                ];
                (Op::Screen, size.into(), None)
            }
            Ask::PutAway => (Op::PutAway, Members::new(), None),
        };
        if let Some(put) = &put {
            for (name, value) in put.manifest().iter() {
                args.insert(name.to_owned(), value.clone());
            }
        }
        let id = self.next;
        let request = Request {
            id,
            win: win.clone(),
            op,
            args,
            of: put.as_ref().map(Put::parts),
        };
        let first = ToDriver::Request(request).frame();
        let first = first.ok_or(NotAsked::TooLarge)?;
        self.next += 1;
        if op == Op::Screen {
            self.screen = Some(Screen {
                id,
                came: 0,
                told: 0,
                seen: 0,
                sent: 0,
                took: 0,
            });
        }
        let waiting = Waiting {
            win,
            puts: put.is_some(),
            text: Vec::new(),
            chunks: 0,
            of: None,
        };
        self.waiting.insert(id, waiting);
        Ok(Sent {
            id,
            frames: Frames::of(id, first, put),
        })
    }

    /// Waits no longer for the answer of `id`, which may have been done all
    /// the same: whatever comes of it is let go. A screen that was asked for
    /// is ended by `close_screen`.
    pub(crate) fn forget(&mut self, id: u64) {
        self.waiting.remove(&id);
        self.screen.take_if(|screen| screen.id == id);
    }

    /// One chunk of an answer. It is held only next in order, and the
    /// driver is told of the last held. Of an answer nobody waits for, or
    /// of which no more is wanted, the driver is told the last there is, so
    /// that it lets it go.
    fn chunk(&mut self, chunk: Chunk, taken: &mut Taken) {
        let Chunk { id, seq, of, part } = chunk;
        if seq >= of {
            return;
        }
        let ack = |seq| ToDriver::Ack(Numbered { id, seq });
        let Some(waiting) = self.waiting.get_mut(&id) else {
            return taken.say(&ack(of - 1));
        };
        // The driver cuts an answer into chunks that each hold something.
        let failed = if part.0.is_empty() || *waiting.of.get_or_insert(of) != of {
            Some(Failed::Lost)
        } else if seq > waiting.chunks {
            let seq = waiting.chunks;
            return taken.say(&ToDriver::Again(Numbered { id, seq }));
        } else if seq < waiting.chunks {
            return taken.say(&ack(waiting.chunks - 1));
        } else if waiting.text.len() + part.0.len() > MAX_RESPONSE {
            Some(Failed::TooLarge)
        } else {
            waiting.text.extend(part.0);
            waiting.chunks += 1;
            None
        };
        if let Some(failed) = failed {
            taken.say(&ack(of - 1));
            self.waiting.remove(&id);
            return self.failed(id, failed, taken);
        }
        taken.say(&ack(seq));
        if seq + 1 < of {
            return;
        }
        let Some(waiting) = self.waiting.remove(&id) else {
            return;
        };
        match read_answer(&waiting.text) {
            Ok(answer) => {
                // A window shows the put it was answered with last.
                if waiting.puts {
                    self.shown.retain(|_, win| *win != waiting.win);
                    self.shown.insert(id, waiting.win);
                }
                taken.answered(id, Ok(answer));
            }
            Err(failed) => self.failed(id, failed, taken),
        }
    }

    /// The request `id`, which waits no more, came to nothing. A screen's
    /// connection is over with it.
    fn failed(&mut self, id: u64, failed: Failed, taken: &mut Taken) {
        self.screen.take_if(|screen| screen.id == id);
        taken.answered(id, Err(failed));
    }

    /// A page's call names the put its document belongs to. The driver shows
    /// a put's entry before it answers the request, so one that waits counts
    /// as well as the one its window shows.
    fn called(&mut self, call: u64, asked: Option<Asked>, taken: &mut Taken) {
        if !self.calls.insert(call) {
            return;
        }
        let reads = asked.is_some();
        let kept = asked.filter(|asked| {
            let waits = self.waiting.get(&asked.put);
            let of = waits.filter(|waiting| waiting.puts).map(|it| &it.win);
            of.or(self.shown.get(&asked.put)) == Some(&asked.win)
        });
        taken.heard.push(match kept {
            Some(Asked { win, put, body }) => Heard::Called {
                call,
                win,
                put,
                body: body.0,
            },
            None => Heard::CalledAmiss { call, reads },
        });
    }

    /// The frame that answers the call `call`, once. One too large for the
    /// driver leaves it to be answered with less.
    pub(crate) fn respond(
        &mut self,
        call: u64,
        status: u16,
        body: String,
    ) -> Result<Vec<u8>, NotSent> {
        if !self.calls.contains(&call) {
            return Err(NotSent::Ended);
        }
        let response = Response {
            id: call,
            status: status.into(),
            body,
        };
        let frame = ToDriver::Response(response).frame();
        let frame = frame.ok_or(NotSent::TooLarge)?;
        self.calls.remove(&call);
        Ok(frame)
    }

    /// The frame that hands the document that made `call` one event of the
    /// run it started, under the token its page minted. Those written before
    /// the call's answer reach the page before it.
    pub(crate) fn tell(&self, call: u64, ev: &str, event: Members) -> Result<Vec<u8>, NotSent> {
        if !self.calls.contains(&call) {
            return Err(NotSent::Ended);
        }
        let event = RunEvent {
            id: call,
            ev: ev.to_owned(),
            event,
        };
        ToDriver::RunEvent(event).frame().ok_or(NotSent::TooLarge)
    }

    /// The screen's next bytes. One out of its turn, of more than a message
    /// holds, or past those that may be on their way ends the connection.
    fn drawn(&mut self, drawn: DrawnId, taken: &mut Taken) {
        let Some(screen) = self.screen.as_mut().filter(|it| it.id == drawn.id) else {
            return;
        };
        let stands = drawn.seq == screen.came
            && drawn.seq < screen.told + SCREEN_IN_FLIGHT
            && drawn.bytes.0.len() <= SCREEN_PART_BYTES;
        if !stands {
            return self.end_screen(taken);
        }
        screen.came += 1;
        taken.heard.push(Heard::DrawnId {
            id: drawn.id,
            messages: screen.came,
            bytes: drawn.bytes.0,
        });
    }

    fn screen_took(&mut self, took: Numbered, taken: &mut Taken) {
        let ours = |screen: &&mut Screen| screen.id == took.id && took.seq < screen.sent;
        let Some(screen) = self.screen.as_mut().filter(ours) else {
            return;
        };
        if took.seq < screen.took {
            return;
        }
        screen.took = took.seq + 1;
        taken.heard.push(Heard::ScreenTook {
            id: screen.id,
            messages: screen.took,
        });
    }

    /// Tells the driver, once for all of them, which of the screen's bytes
    /// came: none that would let it be further ahead of whoever sees it than
    /// `TO_VIEWER`.
    fn tell_screen(&mut self, taken: &mut Taken) {
        let Some(screen) = &mut self.screen else {
            return;
        };
        let upto = screen.came.min(screen.seen + TO_VIEWER - SCREEN_IN_FLIGHT);
        if upto > screen.told {
            screen.told = upto;
            taken.say(&ToDriver::ScreenTook(Numbered {
                id: screen.id,
                seq: upto - 1,
            }));
        }
    }

    /// The screen's connection, asked for or open, is over: the driver is
    /// told, and its request waited for no more.
    fn end_screen(&mut self, taken: &mut Taken) {
        if let Some(screen) = self.screen.take() {
            self.waiting.remove(&screen.id);
            taken.say(&ToDriver::ScreenEnd(screen.id));
            taken.heard.push(Heard::ScreenEnded(screen.id));
        }
    }

    /// Whoever sees the screen `id` took its first `messages`: what the
    /// driver is told of it, where it may send more now.
    pub(crate) fn seen(&mut self, id: u64, messages: u64) -> Option<Vec<u8>> {
        let mut taken = Taken::default();
        let screen = self.screen.as_mut().filter(|screen| screen.id == id)?;
        screen.seen = messages.clamp(screen.seen, screen.came);
        self.tell_screen(&mut taken);
        taken.write.pop()
    }

    /// The frame of the next bytes a person sends the screen `id`: at most
    /// `SCREEN_PART_BYTES`, and `SCREEN_IN_FLIGHT` such at once. One that is
    /// not written is a piece the connection misses: `close_screen` ends it.
    pub(crate) fn send(&mut self, id: u64, bytes: Vec<u8>) -> Result<Vec<u8>, NotSent> {
        let screen = self.screen.as_mut().filter(|screen| screen.id == id);
        let screen = screen.ok_or(NotSent::Ended)?;
        if screen.sent - screen.took >= SCREEN_IN_FLIGHT {
            return Err(NotSent::Full);
        }
        let drawn = DrawnId {
            id,
            seq: screen.sent,
            bytes: Bytes(bytes),
        };
        let fits = drawn.bytes.0.len() <= SCREEN_PART_BYTES;
        let frame = fits.then(|| ToDriver::DrawnId(drawn).frame()).flatten();
        let frame = frame.ok_or(NotSent::TooLarge)?;
        screen.sent += 1;
        Ok(frame)
    }

    /// The frame that says how large the person sees the screen `id` from
    /// now on, while its connection goes on.
    pub(crate) fn resize(&self, id: u64, size: Size) -> Option<Vec<u8>> {
        self.screen.as_ref().filter(|screen| screen.id == id)?;
        ToDriver::ScreenSize(id, size).frame()
    }

    /// The frame that ends the screen's connection `id`, if it stands. The
    /// browser and what it shows stay as they are.
    pub(crate) fn close_screen(&mut self, id: u64) -> Option<Vec<u8>> {
        let mut taken = Taken::default();
        self.screen.as_ref().filter(|screen| screen.id == id)?;
        self.end_screen(&mut taken);
        taken.write.pop()
    }

    /// The driver is gone: all it leaves with no answer.
    pub(crate) fn cut(self) -> Cut {
        Cut {
            requests: self.waiting.into_keys().collect(),
            calls: self.calls.into_iter().collect(),
            screen: self.screen.map(|screen| screen.id),
        }
    }
}

/// What an answer's text says, or why there is none.
fn read_answer(text: &[u8]) -> Result<Members, Failed> {
    let answer = json::read_within(text, MAX_VALUES)
        .ok()
        .and_then(Members::read);
    let mut answer = answer.ok_or(Failed::Lost)?;
    if let Some(Value::Object(done)) = answer.remove("ok") {
        return Ok(done);
    }
    let error = answer.get("error").ok_or(Failed::Lost)?;
    let said = |of: &Value, name: &str| of.get(name)?.as_text().map(str::to_owned);
    let refused = said(error, "code").zip(said(error, "message"));
    let (code, message) = refused.ok_or(Failed::Lost)?;
    let shown = error.get("box").filter(|_| code == BOX);
    let shown = shown.and_then(|shown| said(shown, "kind").zip(said(shown, "words")));
    Err(match shown {
        Some((kind, words)) => Failed::Box {
            message,
            kind,
            words,
        },
        None => Failed::Refused { code, message },
    })
}
