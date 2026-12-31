// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The one stream between a home and its Locus's runtime
//! (`locus_stream.json`). The home dials it, over TLS 1.3, and takes nobody
//! for its Locus who has not a key its identities name (`identity`). Its
//! hello says which opening of which home it is, under a key only the two
//! have and for this one connection. Everything either asks of the other goes
//! over it from then on, each in an exchange of its own.
//!
//! A frame is a length, a kind, the exchange it is of and a payload: a
//! control document in its canonical form, or bytes. `Ledger` is what one
//! end holds the other to. Nothing here reads a socket or a clock.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

use crate::b64;
use crate::digest::encode_hex;
use crate::id::HomeId;
use crate::json;
use crate::locus::host_api;
use crate::locus::worker::WorkerKey;
use crate::mac::{self, Field, InvalidField};
use crate::secret::eq_ct;

/// The version a hello names, which the protocol negotiated names too.
pub const VERSION: u64 = 6;
/// The protocol both ends name as they begin TLS.
pub const ALPN: &[u8] = b"cyfr-locus/6";
/// The label both ends draw a connection's own bytes by, which no other
/// connection has.
pub const EXPORTER: &str = "EXPORTER-cyfr-locus/6";
const HELLO: &str = "cyfr-locus/v1/runtime/hello";

/// The bytes before every payload: four of the length of all that follows
/// them, one of the kind and four of the exchange.
pub const HEAD_BYTES: usize = 9;
/// What the length counts besides the payload.
const COUNTED: usize = HEAD_BYTES - 4;
pub const MAX_CONTROL_BYTES: usize = 64 * 1024;
pub const MAX_DATA_BYTES: usize = 32 * 1024;

/// How many bytes either end may send in one exchange before the other has
/// taken any, the most it ever may, and the most in all of them. Credit is
/// given back as what came is taken, so that no end holds more than the last
/// that nobody took.
pub const EXCHANGE_FIRST: u64 = 2 * 1024;
pub const EXCHANGE_CREDIT: u64 = 256 * 1024;
pub const CONNECTION_CREDIT: u64 = 4 * 1024 * 1024;
/// How much of the connection's credit an end keeps back before it gives it
/// all back at once, in a frame.
pub const CONNECTION_OWED: u64 = CONNECTION_CREDIT / 8;
/// What an end may lend exchanges beyond their first: what of the connection's
/// is left once each that may be open, of either end's, has its own.
pub const SPARE: u64 =
    CONNECTION_CREDIT - CONNECTION_OWED - 2 * MAX_EXCHANGES as u64 * EXCHANGE_FIRST;
/// How many exchanges of one end's may be open at once, and how many of
/// Locus's are for `is_reserved` alone.
pub const MAX_EXCHANGES: usize = 512;
pub const RESERVED_EXCHANGES: usize = 128;
/// How many of the attempts it holds a welcome names at the most.
pub const MAX_WELCOMED: usize = 512;

/// How often each end says something, how long the home hears nothing before
/// it dials again, and how long Locus does before it ends what the home runs:
/// no longer than the home's own lease of its file lasts.
pub const PING_EVERY_MS: u64 = 5_000;
pub const SILENT_FOR_MS: u64 = 10_000;
pub const ENDS_AFTER_MS: u64 = 15_000;
/// How long a connection may take to be made, and its hello to be answered.
pub const GREETED_WITHIN_MS: u64 = 5_000;
/// How long the home waits before it dials again, the least and the most.
pub const AGAIN_AFTER_MS: (u64, u64) = (100, 5_000);

/// Whether an exchange that asks for `op` may be one of the reserved: what a
/// run is held by, begins and ends with, which no guest starts.
pub fn is_reserved(op: &str) -> bool {
    matches!(
        op,
        "attach"
            | "renew"
            | "complete"
            | "fail"
            | "release_child"
            | "runner_exited"
            | "report_events"
    )
}

/// Which end of the stream.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum End {
    Home,
    Locus,
}

impl End {
    pub const fn other(self) -> Self {
        match self {
            Self::Home => Self::Locus,
            Self::Locus => Self::Home,
        }
    }

    /// The first exchange it opens. Each after it is two on.
    pub const fn first(self) -> u32 {
        match self {
            Self::Home => 1,
            Self::Locus => 2,
        }
    }

    /// Whose an exchange of this number is.
    const fn of(exchange: u32) -> Self {
        if exchange.is_multiple_of(2) {
            Self::Locus
        } else {
            Self::Home
        }
    }
}

/// Why the stream is over. Whoever meets one closes the connection.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Broken {
    /// A payload longer than one of its kind may be, or none.
    Length,
    UnknownKind,
    /// No document of this wire, or one in another form than its canonical.
    Malformed,
    /// A frame that has no place here.
    OutOfOrder,
    /// Data past the credit its sender had, or credit past the most there is.
    PastCredit,
    /// More bytes than were declared.
    PastLength,
    TooMany,
}

impl Broken {
    pub const fn name(self) -> &'static str {
        match self {
            Self::Length => "length",
            Self::UnknownKind => "unknown_kind",
            Self::Malformed => "malformed",
            Self::OutOfOrder => "out_of_order",
            Self::PastCredit => "past_credit",
            Self::PastLength => "past_length",
            Self::TooMany => "too_many",
        }
    }
}

/// The first frame of a connection, the home's.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Hello {
    pub v: u64,
    pub home: HomeId,
    /// Which opening of the home it is, and which it is in their order.
    pub activation: String,
    pub generation: u64,
    mac: String,
}

impl Hello {
    /// The hello of this opening, for the connection `exporter` is of alone.
    pub fn sign(
        key: &WorkerKey,
        home: HomeId,
        activation: &str,
        generation: u64,
        exporter: &[u8; 32],
    ) -> Result<Self, InvalidField> {
        Ok(Self {
            v: VERSION,
            home,
            activation: activation.to_owned(),
            generation,
            mac: tag(key, home, activation, generation, exporter)?,
        })
    }

    /// Whether whoever said it has `key`, and said it on this connection.
    pub fn is_of(&self, key: &WorkerKey, exporter: &[u8; 32]) -> bool {
        let tag = tag(key, self.home, &self.activation, self.generation, exporter);
        tag.is_ok_and(|tag| eq_ct(tag.as_bytes(), self.mac.as_bytes()))
    }
}

fn tag(
    key: &WorkerKey,
    home: HomeId,
    activation: &str,
    generation: u64,
    exporter: &[u8; 32],
) -> Result<String, InvalidField> {
    let (home, exporter) = (home.to_string(), encode_hex(exporter));
    let fields = [
        Field::Text(&home),
        Field::Text(activation),
        Field::Integer(generation),
        Field::Text(&exporter),
    ];
    let tag = mac::derive(key.held(), HELLO, &fields)?;
    Ok(b64::encode_url(tag.expose_secret()))
}

/// Locus's answer to a hello it takes.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Welcome {
    pub service: String,
    /// The service's own start, which every assignment names.
    pub boot: String,
    /// The attempts of this opening it holds, as many as are named.
    pub attempts: Vec<String>,
}

/// Why Locus does not take a hello. It says so and closes the connection.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Unwelcome {
    UnknownVersion,
    /// It has no such home, or no more.
    UnknownHome,
    BadMac,
    /// A later opening of the home was here.
    StaleGeneration,
    /// Another opening of the same generation is.
    MemberMismatch,
}

impl Unwelcome {
    pub const ALL: [Self; 5] = [
        Self::UnknownVersion,
        Self::UnknownHome,
        Self::BadMac,
        Self::StaleGeneration,
        Self::MemberMismatch,
    ];
}

/// Which opening of a home Locus last welcomed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Opening<'a> {
    pub generation: u64,
    pub activation: &'a str,
}

/// What a hello that verifies comes to, where `held` was welcomed before it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Fenced {
    /// It is the first, or the same opening once more, whose stream before
    /// this one is over.
    Welcome,
    /// Everything of the opening before it ends first.
    TakesOver,
    Refused(Unwelcome),
}

pub fn fence(held: Option<Opening<'_>>, new: Opening<'_>) -> Fenced {
    match held {
        None => Fenced::Welcome,
        Some(held) if new.generation < held.generation => {
            Fenced::Refused(Unwelcome::StaleGeneration)
        }
        Some(held) if new.generation > held.generation => Fenced::TakesOver,
        Some(held) if new.activation == held.activation => Fenced::Welcome,
        Some(_) => Fenced::Refused(Unwelcome::MemberMismatch),
    }
}

/// What an exchange asks for.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Open {
    pub op: String,
    /// How long what is asked is, which follows as data.
    pub bytes: u64,
    /// Under which keys of its attempt's a runner's call is made. The
    /// service's own have none, and nor have the home's.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub header: Option<String>,
}

/// How an exchange is answered.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Answer {
    pub status: u16,
    /// How long the answer is, which follows as data. One that says nothing
    /// of it goes on until `end`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bytes: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Credit {
    pub bytes: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Nothing {}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Refused {
    pub why: Unwelcome,
}

/// What a control frame says.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Control {
    Hello(Hello),
    Welcome(Welcome),
    Refused(Refused),
    Ping(Nothing),
    /// So much more may be sent, in this exchange or in all.
    Credit(Credit),
    Open(Open),
    Answer(Answer),
    /// An answer of no declared length is over.
    End(Nothing),
    /// By who opened the exchange: it waits for no answer. By the other: none
    /// is coming, and nobody can say what became of what was asked.
    Cancel(Nothing),
}

impl Control {
    pub const PING: Self = Self::Ping(Nothing {});
    pub const END: Self = Self::End(Nothing {});
    pub const CANCEL: Self = Self::Cancel(Nothing {});

    pub const fn credit(bytes: u64) -> Self {
        Self::Credit(Credit { bytes })
    }

    fn encode(&self) -> Result<String, Broken> {
        json::text(self)
            .and_then(|text| json::read(text.as_bytes()).ok())
            .and_then(|value| crate::jcs::canonical(&value).ok())
            .ok_or(Broken::Malformed)
    }

    fn decode(payload: &[u8]) -> Result<Self, Broken> {
        // A name given twice is refused before it is read as any document.
        json::read(payload).map_err(|_| Broken::Malformed)?;
        let read: Self = serde_json::from_slice(payload).map_err(|_| Broken::Malformed)?;
        if read.encode()?.as_bytes() == payload {
            Ok(read)
        } else {
            Err(Broken::Malformed)
        }
    }

    /// Whether it is said of the connection, of an exchange, or of either.
    const fn is_of(&self, exchange: u32) -> bool {
        match self {
            Self::Hello(_) | Self::Welcome(_) | Self::Refused(_) | Self::Ping(_) => exchange == 0,
            Self::Credit(_) => true,
            Self::Open(_) | Self::Answer(_) | Self::End(_) | Self::Cancel(_) => exchange != 0,
        }
    }
}

/// One frame.
#[derive(Clone, PartialEq, Eq)]
pub enum Frame {
    Control { exchange: u32, says: Control },
    Data { exchange: u32, bytes: Vec<u8> },
}

/// Its exchange and what kind it is, and never what it carries.
impl std::fmt::Debug for Frame {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Control { exchange, .. } => write!(f, "a control frame of exchange {exchange}"),
            Self::Data { exchange, bytes } => {
                write!(f, "{} bytes of exchange {exchange}", bytes.len())
            }
        }
    }
}

const CONTROL: u8 = b'c';
const DATA: u8 = b'd';

/// What the bytes before a payload say.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Head {
    is_data: bool,
    exchange: u32,
    /// How many bytes of payload follow.
    pub bytes: usize,
}

impl Head {
    /// It is read, and refused, before any room is made for what follows.
    pub fn read(head: &[u8; HEAD_BYTES]) -> Result<Self, Broken> {
        let [a, b, c, d, kind, e, f, g, h] = *head;
        let most = match kind {
            CONTROL => MAX_CONTROL_BYTES,
            DATA => MAX_DATA_BYTES,
            _ => return Err(Broken::UnknownKind),
        };
        let counted = u32::from_be_bytes([a, b, c, d]) as usize;
        let bytes = counted
            .checked_sub(COUNTED)
            .filter(|bytes| (1..=most).contains(bytes))
            .ok_or(Broken::Length)?;
        Ok(Self {
            is_data: kind == DATA,
            exchange: u32::from_be_bytes([e, f, g, h]),
            bytes,
        })
    }
}

impl Frame {
    pub const fn exchange(&self) -> u32 {
        match self {
            Self::Control { exchange, .. } | Self::Data { exchange, .. } => *exchange,
        }
    }

    /// The frame as it crosses.
    pub fn write(&self) -> Result<Vec<u8>, Broken> {
        let (kind, most, document);
        let payload = match self {
            Self::Control { says, .. } => {
                document = says.encode()?;
                (kind, most) = (CONTROL, MAX_CONTROL_BYTES);
                document.as_bytes()
            }
            Self::Data { bytes, .. } => {
                (kind, most) = (DATA, MAX_DATA_BYTES);
                bytes
            }
        };
        if !(1..=most).contains(&payload.len()) {
            return Err(Broken::Length);
        }
        let counted = u32::try_from(payload.len() + COUNTED).map_err(|_| Broken::Length)?;
        let mut out = Vec::with_capacity(HEAD_BYTES + payload.len());
        out.extend(counted.to_be_bytes());
        out.push(kind);
        out.extend(self.exchange().to_be_bytes());
        out.extend(payload);
        Ok(out)
    }

    /// The frame `head` begins, whose payload is `payload`.
    pub fn read(head: Head, payload: Vec<u8>) -> Result<Self, Broken> {
        let exchange = head.exchange;
        if payload.len() != head.bytes {
            return Err(Broken::Length);
        }
        if head.is_data {
            let bytes = payload;
            return (exchange != 0)
                .then_some(Self::Data { exchange, bytes })
                .ok_or(Broken::OutOfOrder);
        }
        let says = Control::decode(&payload)?;
        says.is_of(exchange)
            .then_some(Self::Control { exchange, says })
            .ok_or(Broken::OutOfOrder)
    }
}

/// What of an answer is still to come.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Answered {
    Not,
    Left(u64),
    UntilEnd,
}

/// One exchange that is open.
#[derive(Debug)]
struct Exchange {
    /// What of its question is still to come.
    asked: u64,
    answered: Answered,
    /// How much this end and the other may still send in it.
    ours: u64,
    theirs: u64,
}

/// What one end knows of a stream whose hello was welcomed: which exchanges
/// are open and how much each end may send. What this end sends is written
/// down here as it goes, and what the other sends is held to it.
#[derive(Debug)]
pub struct Ledger {
    own: End,
    open: BTreeMap<u32, Exchange>,
    /// The last exchange each end opened, or 0.
    last: [u32; 2],
    ours: u64,
    theirs: u64,
}

/// What a frame of the other end's is to this one.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Took {
    /// It is of the connection.
    Heard,
    /// It is of an exchange that is open, or that it opened.
    Its {
        /// Whether nothing more of the exchange comes from the other end:
        /// its question is whole, or its answer is.
        is_whole: bool,
    },
    /// It is of an exchange that is over here, and was on its way. Of data the
    /// connection's credit is to be given back at once.
    Late,
}

impl Ledger {
    pub fn new(own: End) -> Self {
        Self {
            own,
            open: BTreeMap::new(),
            last: [0; 2],
            ours: CONNECTION_CREDIT,
            theirs: CONNECTION_CREDIT,
        }
    }

    const fn last(&self, by: End) -> u32 {
        self.last[by as usize]
    }

    /// The exchange this end opens next, or none once it has no number left:
    /// the stream is then over, and another begins at the first.
    pub fn next(&self) -> Option<u32> {
        match self.last(self.own) {
            0 => Some(self.own.first()),
            last => last.checked_add(2),
        }
    }

    pub fn is_open(&self, exchange: u32) -> bool {
        self.open.contains_key(&exchange)
    }

    /// How many exchanges `by` opened that are open.
    pub fn count(&self, by: End) -> usize {
        self.open.keys().filter(|it| End::of(**it) == by).count()
    }

    /// How much this end may send in `exchange` now.
    pub fn may_send(&self, exchange: u32) -> u64 {
        let its = self.open.get(&exchange).map_or(0, |it| it.ours);
        its.min(self.ours)
    }

    /// Writes down what this end sends. Fails for what it may not.
    pub fn sends(&mut self, frame: &Frame) -> Result<(), Broken> {
        self.goes(self.own, frame).map(drop)
    }

    /// Holds the other end to what it may send.
    pub fn takes(&mut self, frame: &Frame) -> Result<Took, Broken> {
        self.goes(self.own.other(), frame)
    }

    /// `frame`, which `by` sends.
    fn goes(&mut self, by: End, frame: &Frame) -> Result<Took, Broken> {
        let exchange = frame.exchange();
        let says = match frame {
            Frame::Data { bytes, .. } => return self.data(by, exchange, bytes.len() as u64),
            Frame::Control { says, .. } => says,
        };
        if exchange == 0 {
            return match says {
                Control::Ping(_) => Ok(Took::Heard),
                Control::Credit(Credit { bytes }) => {
                    let may = if by == self.own {
                        &mut self.theirs
                    } else {
                        &mut self.ours
                    };
                    lends(may, *bytes, CONNECTION_CREDIT).map(|()| Took::Heard)
                }
                Control::Hello(_)
                | Control::Welcome(_)
                | Control::Refused(_)
                | Control::Open(_)
                | Control::Answer(_)
                | Control::End(_)
                | Control::Cancel(_) => Err(Broken::OutOfOrder),
            };
        }
        if let Control::Open(open) = says {
            return self.opens(by, exchange, open);
        }
        let whose = End::of(exchange);
        if exchange > self.last(whose) {
            return Err(Broken::OutOfOrder);
        }
        let own = self.own;
        let Some(it) = self.open.get_mut(&exchange) else {
            return Ok(Took::Late);
        };
        let mut is_whole = false;
        match says {
            Control::Credit(Credit { bytes }) => {
                let may = if by == own {
                    &mut it.theirs
                } else {
                    &mut it.ours
                };
                lends(may, *bytes, EXCHANGE_CREDIT)?;
            }
            Control::Answer(answer) if whose != by && it.answered == Answered::Not => {
                it.answered = answer.bytes.map_or(Answered::UntilEnd, Answered::Left);
                is_whole = it.answered == Answered::Left(0);
            }
            Control::End(_) if whose != by && it.answered == Answered::UntilEnd => is_whole = true,
            Control::Cancel(_) => is_whole = true,
            Control::Hello(_)
            | Control::Welcome(_)
            | Control::Refused(_)
            | Control::Ping(_)
            | Control::Open(_)
            | Control::Answer(_)
            | Control::End(_) => return Err(Broken::OutOfOrder),
        }
        if is_whole {
            self.open.remove(&exchange);
        }
        Ok(Took::Its { is_whole })
    }

    fn opens(&mut self, by: End, exchange: u32, open: &Open) -> Result<Took, Broken> {
        if End::of(exchange) != by || exchange <= self.last(by) {
            return Err(Broken::OutOfOrder);
        }
        if self.count(by) >= MAX_EXCHANGES {
            return Err(Broken::TooMany);
        }
        self.last[by as usize] = exchange;
        let it = Exchange {
            asked: open.bytes,
            answered: Answered::Not,
            ours: EXCHANGE_FIRST,
            theirs: EXCHANGE_FIRST,
        };
        self.open.insert(exchange, it);
        Ok(Took::Its {
            is_whole: open.bytes == 0,
        })
    }

    fn data(&mut self, by: End, exchange: u32, bytes: u64) -> Result<Took, Broken> {
        let whose = End::of(exchange);
        if exchange > self.last(whose) {
            return Err(Broken::OutOfOrder);
        }
        let own = self.own;
        let of_all = if by == own {
            &mut self.ours
        } else {
            &mut self.theirs
        };
        *of_all = of_all.checked_sub(bytes).ok_or(Broken::PastCredit)?;
        let Some(it) = self.open.get_mut(&exchange) else {
            return Ok(Took::Late);
        };
        let may = if by == own {
            &mut it.ours
        } else {
            &mut it.theirs
        };
        *may = may.checked_sub(bytes).ok_or(Broken::PastCredit)?;
        let left = |left: u64| left.checked_sub(bytes).ok_or(Broken::PastLength);
        let is_whole = if whose == by {
            it.asked = left(it.asked)?;
            it.asked == 0
        } else {
            match it.answered {
                Answered::Not => return Err(Broken::OutOfOrder),
                Answered::UntilEnd => false,
                Answered::Left(some) => {
                    let some = left(some)?;
                    it.answered = Answered::Left(some);
                    some == 0
                }
            }
        };
        if is_whole && whose != by {
            self.open.remove(&exchange);
        }
        Ok(Took::Its { is_whole })
    }
}

/// `bytes` more of `may`, of which there is never more than `most`.
fn lends(may: &mut u64, bytes: u64, most: u64) -> Result<(), Broken> {
    let more = may.checked_add(bytes).filter(|more| *more <= most);
    *may = more.filter(|_| bytes > 0).ok_or(Broken::PastCredit)?;
    Ok(())
}

/// Whether `op` is one Locus asks a home for.
pub fn is_asked_of_a_home(op: &str) -> bool {
    host_api::Callback::from_name(op).is_some()
}

#[cfg(test)]
#[path = "stream/tests.rs"]
mod tests;
