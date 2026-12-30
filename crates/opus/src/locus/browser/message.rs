// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a frame says, each way.
//!
//! A body that is none of the driver's messages, member for member, is
//! passed over: it reads as none.

use std::fmt;

use prima::b64;
use prima::json::{self, Members, Value};

use super::frame;
use super::{CALL_MAX_BODY, MAX_TO_DRIVER, MAX_VALUES};
use crate::locus::members::{Made, Record, Taken, Typed, records, unsaid, words};

/// Bytes, which the wire carries in base64.
#[derive(Clone, PartialEq, Eq)]
pub(crate) struct Bytes(pub(crate) Vec<u8>);

impl Typed for Bytes {
    fn read(value: Value) -> Option<Self> {
        b64::decode(value.as_text()?).map(Self)
    }

    fn write(&self) -> Value {
        Value::Text(b64::encode(&self.0))
    }
}

/// How many there are alone: they are what a page shows or a person types.
impl fmt::Debug for Bytes {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{} bytes", self.0.len())
    }
}

words! {
    /// What Aqua does in a window, by the words of its tool. What the home
    /// alone asks for is none of them.
    Act {
        Open = "open",
        /// Opens the address of the tab in front in Aqua's.
        Front = "front",
        Read = "read",
        Click = "click",
        Type = "type",
        Key = "key",
        Screenshot = "screenshot",
        Close = "close",
    }

    /// What a request asks the browser for, in one window.
    Op {
        Open = "open",
        Front = "front",
        Read = "read",
        Click = "click",
        Type = "type",
        Key = "key",
        Screenshot = "screenshot",
        Close = "close",
        /// Shows a page the home puts.
        Page = "page",
        /// Shows a person the screen, with the window in front.
        Screen = "screen",
        /// Closes the window, once its tabs were told.
        PutAway = "putaway",
        /// Makes a window again of the tabs it was told with.
        Restore = "restore",
    }

    /// Whose a tab is.
    Whose {
        /// The one Aqua acts in,
        Aqua = "aqua",
        /// one a page opened, which closes with the page's,
        Page = "page",
        /// or one the person opened.
        Person = "person",
    }
}

records! {
    /// The driver's first message, once its browser answers or could not
    /// start.
    Hello {
        version "v": u64,
        /// The bytes of an answer in one chunk.
        chunk: u64,
        /// How long an answer is kept for the home.
        keep_ms: u64,
        /// Why there is no browser, in a sentence for a person.
        error: Option<String>,
    }

    /// One chunk of an answer.
    Chunk {
        id: u64,
        seq: u64,
        /// How many there are.
        of: u64,
        part: Bytes,
    }

    /// A chunk, or a piece of the screen's, by its number.
    Numbered {
        id: u64,
        seq: u64,
    }

    /// The next bytes of the screen's connection, either way.
    DrawnId {
        id: u64,
        seq: u64,
        bytes: Bytes,
    }

    /// A call of the home a page made.
    Asked {
        win: String,
        /// The request that put the page.
        put: u64,
        body: Bytes,
    }

    /// The tabs of one window, in the order they stand.
    Tabs {
        win: String,
        tabs: Vec<Tab>,
        /// The place of the one in front.
        front: u64,
    }

    Tab {
        /// Of the web alone. It can carry a secret.
        url: String,
        by: Whose,
    }

    Request {
        id: u64,
        win: String,
        op: Op,
        args: Members,
        /// How many parts follow it.
        of: Option<u64>,
    }

    /// The next bytes of a put.
    Part {
        id: u64,
        seq: u64,
        part: Bytes,
    }

    /// How large the person sees the screen.
    Size {
        width: u64,
        height: u64,
    }

    /// The response a page's call is given.
    Response {
        id: u64,
        status: u64,
        body: String,
    }

    /// One event of the run a page's call started, for the document that
    /// made it.
    RunEvent {
        id: u64,
        /// The token the call's page minted for it.
        ev: String,
        event: Members,
    }
}

/// What the driver says.
#[derive(Clone, PartialEq)]
pub(crate) enum FromDriver {
    Hello(Hello),
    Chunk(Chunk),
    /// It holds no answer to the request of this id, and will not.
    Gone(u64),
    DrawnId(DrawnId),
    /// The screen took the home's bytes up to this one.
    ScreenTook(Numbered),
    /// The screen's connection of this id is over.
    ScreenEnded(u64),
    /// A page's call, numbered by the driver. One of which nothing but its
    /// number reads asks for nothing, and is still to be answered.
    Called(u64, Option<Asked>),
    /// The driver gave the call of this id up.
    CallEnded(u64),
    /// The threads whose windows stand, all of them.
    Windows(Vec<String>),
    Tabs(Tabs),
    /// Its browser has ended, and what that wrote is written.
    Bye,
}

/// What the home says.
#[derive(Clone, PartialEq)]
pub(crate) enum ToDriver {
    Request(Request),
    Part(Part),
    /// The home holds the chunks up to this one, or wants no more of the
    /// answer when it is the last.
    Ack(Numbered),
    /// The answer is to be sent again from this chunk on.
    Again(Numbered),
    DrawnId(DrawnId),
    /// The home took the screen's bytes up to this one.
    ScreenTook(Numbered),
    ScreenSize(u64, Size),
    ScreenEnd(u64),
    Response(Response),
    RunEvent(RunEvent),
    /// Asks which windows stand, and their tabs.
    Which,
    /// The driver is to end: it says the tabs a last time, closes its
    /// browser and says `bye`.
    End,
}

unsaid!(FromDriver, ToDriver);

impl Act {
    pub(super) const fn op(self) -> Op {
        match self {
            Self::Open => Op::Open,
            Self::Front => Op::Front,
            Self::Read => Op::Read,
            Self::Click => Op::Click,
            Self::Type => Op::Type,
            Self::Key => Op::Key,
            Self::Screenshot => Op::Screenshot,
            Self::Close => Op::Close,
        }
    }
}

impl FromDriver {
    /// What `body` says, or none for what is no message of the driver's.
    pub(crate) fn read(body: &[u8]) -> Option<Self> {
        let (name, mut members) = message(body)?;
        match name.as_str() {
            "hello" => members.record().map(Self::Hello),
            "res" => members.record().map(Self::Chunk),
            "gone" => members.one("id").map(Self::Gone),
            "screen" => members.record().map(Self::DrawnId),
            "screenack" => members.record().map(Self::ScreenTook),
            "screenend" => members.one("id").map(Self::ScreenEnded),
            "call" => {
                let id = members.take("id")?;
                let asked = members.record();
                let fits = |asked: &Asked| asked.body.0.len() <= CALL_MAX_BODY;
                Some(Self::Called(id, asked.filter(fits)))
            }
            "callend" => members.one("id").map(Self::CallEnded),
            "windows" => members.one("names").map(Self::Windows),
            "tabs" => members.record().map(Self::Tabs),
            "bye" => members.all(Self::Bye),
            _ => None,
        }
    }

    /// The body a driver writes it as.
    #[cfg(any(test, feature = "testkit"))]
    pub(crate) fn body(&self) -> String {
        let made = Made::message;
        let made = match self {
            Self::Hello(hello) => hello.give(made("hello")),
            Self::Chunk(chunk) => chunk.give(made("res")),
            Self::Gone(id) => made("gone").with("id", id),
            Self::DrawnId(drawn) => drawn.give(made("screen")),
            Self::ScreenTook(took) => took.give(made("screenack")),
            Self::ScreenEnded(id) => made("screenend").with("id", id),
            Self::Called(id, asked) => {
                let made = made("call").with("id", id);
                match asked {
                    Some(asked) => asked.give(made),
                    None => made,
                }
            }
            Self::CallEnded(id) => made("callend").with("id", id),
            Self::Windows(names) => made("windows").with("names", names),
            Self::Tabs(tabs) => tabs.give(made("tabs")),
            Self::Bye => made("bye"),
        };
        made.line()
    }
}

impl ToDriver {
    /// The frame it is written as, or none for one past what a driver takes.
    pub(crate) fn frame(&self) -> Option<Vec<u8>> {
        let made = Made::message;
        let made = match self {
            Self::Request(request) => request.give(made("req")),
            Self::Part(part) => part.give(made("part")),
            Self::Ack(chunk) => chunk.give(made("ack")),
            Self::Again(chunk) => chunk.give(made("again")),
            Self::DrawnId(drawn) => drawn.give(made("screen")),
            Self::ScreenTook(took) => took.give(made("screenack")),
            Self::ScreenSize(id, size) => size.give(made("screensize").with("id", id)),
            Self::ScreenEnd(id) => made("screenend").with("id", id),
            Self::Response(response) => response.give(made("answer")),
            Self::RunEvent(event) => event.give(made("event")),
            Self::Which => made("which"),
            Self::End => made("end"),
        };
        let body = made.line();
        (body.len() <= MAX_TO_DRIVER).then(|| frame::encode(&body))
    }

    /// What `body` says, as a driver reads it.
    #[cfg(any(test, feature = "testkit"))]
    pub(crate) fn read(body: &[u8]) -> Option<Self> {
        let (name, mut members) = message(body)?;
        match name.as_str() {
            "req" => members.record().map(Self::Request),
            "part" => members.record().map(Self::Part),
            "ack" => members.record().map(Self::Ack),
            "again" => members.record().map(Self::Again),
            "screen" => members.record().map(Self::DrawnId),
            "screenack" => members.record().map(Self::ScreenTook),
            "screensize" => {
                let id = members.take("id")?;
                members.record().map(|size| Self::ScreenSize(id, size))
            }
            "screenend" => members.one("id").map(Self::ScreenEnd),
            "answer" => members.record().map(Self::Response),
            "event" => members.record().map(Self::RunEvent),
            "which" => members.all(Self::Which),
            "end" => members.all(Self::End),
            _ => None,
        }
    }
}

fn message(body: &[u8]) -> Option<(String, Taken)> {
    let mut members = Taken::of(Members::read(json::read_within(body, MAX_VALUES).ok()?)?);
    Some((members.take("t")?, members))
}
