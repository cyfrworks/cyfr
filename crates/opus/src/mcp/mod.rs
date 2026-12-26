// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The one client of whoever speaks the Model Context Protocol.
//!
//! `client` says what is asked and in which order, and is the same whatever
//! a server is reached over. A `Transport` carries one message there and its
//! answer back: `http` by a URL, and another over the session of a program.
//! `message`, `marks` and `events` read and write, and need nothing but
//! their arguments.
//!
//! Everything a server says is a stranger's. It is bounded as it comes, read
//! strictly, and never repeated in a refusal.

pub(crate) mod client;
mod events;
pub(crate) mod http;
pub(crate) mod marks;
pub(crate) mod message;
#[cfg(test)]
mod tests;

use prima::Refusal;
use prima::json::Value;
use prima::task::BoxFuture;
use tokio::time::Instant;

use message::{Fault, Revision};

/// How a server is greeted over a transport.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Greeting {
    /// By asking what it offers, and by a handshake where it turns that away
    /// as one does that speaks the older revision alone.
    Either,
    /// By a handshake. A program is started for whoever speaks to it, and
    /// hears nothing before one.
    Handshake,
}

/// One message on its way to a server.
pub(crate) struct Sent<'a> {
    /// The message, as JSON on one line.
    pub(crate) text: String,
    /// The number its answer comes under. One that is only told has none,
    /// and nothing is waited for once it is gone.
    pub(crate) id: Option<u64>,
    pub(crate) revision: Revision,
    /// What a request of HTTP says of the message beside it, for whoever
    /// routes by headers. A transport that has none leaves them.
    pub(crate) headers: Vec<(String, String)>,
    /// The session the server named when it was greeted, if it named one.
    pub(crate) session: Option<&'a str>,
    /// The most bytes that are read for its answer.
    pub(crate) most: usize,
    /// When it is waited for no longer.
    pub(crate) until: Instant,
    /// Whether it uses a tool, which whoever carries it may have to be let
    /// to as it leaves.
    pub(crate) is_use: bool,
}

/// What came back for a message.
pub(crate) struct Heard {
    /// None for one that was only told.
    pub(crate) answer: Option<Result<Value, Fault>>,
    /// The session the server named beside it.
    pub(crate) session: Option<String>,
}

/// Why a message has no answer.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Unanswered {
    /// It never left, or its server turned it away: nothing was done.
    Refused(Refusal),
    /// The same, by a server that said nothing of the revision it was asked
    /// in, and may know none of it. Whoever greets it concludes that it
    /// speaks the older one, and nobody else concludes anything.
    Unread(Refusal),
    /// It left, or may have, and what its server did with it nobody knows.
    /// The refusal says what became of the answer.
    Lost(Refusal),
    /// Its server does not know who asks any more: the session is over, or
    /// the program was started again. Nothing was done.
    Forgotten,
}

/// What carries messages to one server.
pub(crate) trait Transport: Send + Sync {
    fn greeting(&self) -> Greeting;

    /// Sends `sent` once and whole, and answers what its server said to it.
    /// Whatever else the server says meanwhile is not its answer: a request
    /// of its own, a notification, or the answer to another number. It is
    /// never sent again by whoever carries it.
    fn ask<'a>(&'a self, sent: Sent<'a>) -> BoxFuture<'a, Result<Heard, Unanswered>>;
}
