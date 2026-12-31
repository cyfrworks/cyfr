// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What carries one home's traffic: its `/sync` socket, its HTTP door and
//! the proofs of the device's key, all under the home's session and its exact
//! `Origin`. Whoever implements it tells the `Program` what comes back.

use prima::CardId;
use prima::identity::grammar::Home;
use prima::op::IdempotencyKey;

use crate::outside::Now;
use crate::realm::{Act, Homes};
use crate::wire::{Raw, Text};

/// What a post is of, so that its answer finds it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Errand {
    /// A call too large for a frame, or one the catalog sends here.
    Call(u64),
    /// A piece of an asset.
    Piece(u64),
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

pub trait Transport: Send + Sync {
    /// Opens the home's socket. One that is open already is closed first.
    fn dial(&self, home: &Home);
    fn send(&self, home: &Home, text: &str);
    fn close(&self, home: &Home);
    fn post(&self, home: &Home, post: &Post);
    /// Gives a post up: its answer is not waited for.
    fn abort(&self, home: &Home, errand: Errand);
    /// Proves the device's key to the home once more, with nobody there.
    fn renew(&self, home: &Home);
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
    Dial,
    Send(Text),
    Close,
    Post(Post),
    Abort(Errand),
    Renew,
}

impl Net {
    pub fn carry(&self, home: &Home, by: &dyn Transport) {
        match self {
            Self::Dial => by.dial(home),
            Self::Send(Text(text)) => by.send(home, text),
            Self::Close => by.close(home),
            Self::Post(post) => by.post(home, post),
            Self::Abort(errand) => by.abort(home, *errand),
            Self::Renew => by.renew(home),
        }
    }
}
