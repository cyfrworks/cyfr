// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What carries one home's traffic: its two sockets, its HTTP door and the
//! session they go under, at the exact `Origin` the home has by the way it is
//! reached by. It is named by the address it is here by, whichever way that is. Whoever implements it
//! tells the `Program` what comes back.

use prima::CardId;
use prima::device::whose::HomeKey;
use prima::identity::grammar::Home;
use prima::link::PlainLink;
use prima::op::IdempotencyKey;

use crate::by_link::TunnelKey;
use crate::outside::Now;
use crate::realm::{Act, Homes};
use crate::routes::Route;
use crate::wire::{Raw, Text};

/// Each socket there is with a home.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Line {
    /// The device's channel, which the home knows the device by its key over.
    Device,
    /// `/sync`, under the session.
    Sync,
}

impl Line {
    /// Where the home has it.
    pub const fn path(self) -> &'static str {
        match self {
            Self::Device => "/device/websocket",
            Self::Sync => "/sync",
        }
    }
}

/// One opening of a line. What comes by any but the last is passed over, and
/// no two of a process have one number.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub struct Socket {
    pub line: Line,
    pub nth: u64,
}

/// What a post is of, so that its answer finds it. No two of a process are
/// the same: what one person's home answers late is nothing of the next one's.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Errand {
    /// A call too large for a frame, or one the catalog sends here, of the
    /// home as it was enrolled then.
    Call { enrolled: u64, number: u64 },
    /// A piece of an asset, for one generation of the application.
    Piece { generation: u64, piece: u64 },
}

/// One post at a home's HTTP door.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Post {
    pub errand: Errand,
    /// The operation, whose path is `/api/v2/call/<op>`.
    pub op: String,
    pub args: Raw,
    /// None for an operation that only reads.
    pub idem: Option<IdempotencyKey>,
    pub confirmation: Option<CardId>,
}

/// Why nobody is met at a home, where that is more than that nobody answers.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unmet {
    /// Whoever answers is vouched for by nobody the system trusts, and was told
    /// nothing.
    Untrusted,
    /// This computer does not reach the relay that the home's link goes
    /// through.
    Unrelayed,
    /// Whoever answers knows nothing of homes, and was told nothing.
    NoHome,
    /// Whoever answers does not show that it is this home, or that it is one, and
    /// was told nothing.
    Another,
    /// The home speaks nothing that this app still does.
    TooOld,
}

/// It notices a line that died without a close. Where nothing came over the
/// device's channel for `sync::SILENCE_MS`, it asks the home whether it is
/// there, and closes the channel where nothing comes for `channel::STEP_MS`
/// after that: before the home takes the device for gone, and its session with
/// it. On `/sync` the home asks, and the host listens.
///
/// Whoever answers at a home and is not vouched for by anybody the system
/// trusts is told nothing. `Homes::unmet` is told of that, and of each `Unmet`,
/// in the place of the page or of the socket that there is not.
///
/// Every connection to a home begins with the question whose it is (`whose`),
/// and nothing else goes over one before it is answered. Once the home's key is
/// known, whoever does not show it is none that is met.
pub trait Transport: Send + Sync {
    /// Has `cyfr-dial` say by which tunnel key this installation comes by a
    /// link, and goes nowhere. `Homes::led` is told, by `number`.
    fn leads(&self, number: u64, link: &PlainLink, key: &TunnelKey);
    /// Says by which way a home is reached, before anything is asked there. It
    /// holds until all of the home is dropped, or another way is said. By another
    /// way nothing goes on that was open by this one, its session neither.
    fn through(&self, home: &Home, by: &Route);
    /// Says by which key a home is known. Every connection that opens there from
    /// then on is held to it, for as long as `through` holds.
    fn knows(&self, home: &Home, key: &HomeKey);
    /// Reads the page on which the home names its people's directory
    /// (`prima::device::login`). `Homes::looked` is told.
    fn look(&self, home: &Home);
    /// Opens a socket, in the place of any there is of its line.
    fn dial(&self, home: &Home, socket: Socket);
    /// Sends over a socket. One that is not there any more takes nothing.
    fn send(&self, home: &Home, socket: Socket, text: &str);
    fn close(&self, home: &Home, socket: Socket);
    /// Posts a ticket for the session it is of, which everything but the
    /// device's channel goes under from then on. `Homes::redeemed` is told, by
    /// `number`.
    fn redeem(&self, home: &Home, number: u64, ticket: &str);
    fn post(&self, home: &Home, post: &Post);
    /// Gives a post up: its answer is not waited for, and its connection goes
    /// with it.
    fn abort(&self, home: &Home, errand: Errand);
    /// Drops all there is of the home, its session with it, once what was sent
    /// is on its way. A ticket that is on its way brings no session any more.
    fn leave(&self, home: &Home);
}

/// What the host is told, and what it says is to be done.
pub type Telling<'a> = Box<dyn FnOnce(&mut Homes, Now) -> Vec<Act> + 'a>;

/// The program around the host, as what brings the host something has it.
pub trait Program: Send + Sync {
    /// Tells the host, and does what it says, in order.
    fn tell(&self, then: Telling<'_>);
}

/// What is to be done over the network, for one home.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Net {
    Through(Route),
    Knows(HomeKey),
    Look,
    Dial(Socket),
    Send(Socket, Text),
    Close(Socket),
    Redeem { number: u64, ticket: Text },
    Post(Post),
    Abort(Errand),
    Leave,
}

impl Net {
    pub fn carry(&self, home: &Home, by: &dyn Transport) {
        match self {
            Self::Through(route) => by.through(home, route),
            Self::Knows(key) => by.knows(home, key),
            Self::Look => by.look(home),
            Self::Dial(socket) => by.dial(home, *socket),
            Self::Send(socket, Text(text)) => by.send(home, *socket, text),
            Self::Close(socket) => by.close(home, *socket),
            Self::Redeem {
                number,
                ticket: Text(ticket),
            } => by.redeem(home, *number, ticket),
            Self::Post(post) => by.post(home, post),
            Self::Abort(errand) => by.abort(home, *errand),
            Self::Leave => by.leave(home),
        }
    }
}
