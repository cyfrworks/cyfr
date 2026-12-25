// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The one shape a chat platform is spoken to in: a bridge turns its
//! platform's messages into `Inbound` and `Outbound` into its platform's.
//!
//! A bridge holds no credential. It names where a request goes, and
//! `BridgeCx` has the channel's token attached on the way out.

use std::sync::Arc;

use crate::dest::Method;
use crate::id::StandingId;
use crate::task::BoxFuture;
use crate::teller::Placement;

/// A chat platform CYFR speaks to.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Platform {
    Telegram,
}

/// How a platform's messages arrive.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Transport {
    /// The bridge asks for them, holding a request open.
    Poll,
    /// The bridge holds a socket the platform sends them on.
    Socket,
    /// The platform posts them to this home.
    Webhook,
}

/// One message a platform delivered. Its text is an outsider's.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Inbound {
    /// The platform's own ids, as it writes them.
    pub chat: String,
    pub user: String,
    /// The same for the same message delivered twice.
    pub message: String,
    pub body: String,
}

/// One message to a platform.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Outbound {
    pub chat: String,
    pub body: String,
}

/// What a platform said of a message it took.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Delivered {
    pub message: String,
}

/// A platform's delivery as it was posted, its signature verified.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RawPush {
    pub body: Vec<u8>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BridgeError {
    /// The platform's message is none this bridge knows.
    Malformed,
    /// The platform refused the channel's credential: the person pairs
    /// again.
    Unauthorized,
    /// It answered with an error, or not at all. Asking again may work.
    Unavailable,
    /// The message may have been delivered.
    Uncertain,
    /// The channel ended while the bridge was at work.
    Ended,
}

/// One request a bridge makes of its platform. The token goes where
/// `placement` says and appears nowhere else.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BridgeRequest {
    pub method: Method,
    pub url: String,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
    pub placement: Placement,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BridgeResponse {
    pub status: u16,
    pub body: Vec<u8>,
}

/// What the gateway does for a bridge.
pub trait Sender: Send + Sync {
    fn send(
        &self,
        channel: StandingId,
        request: BridgeRequest,
    ) -> BoxFuture<'_, Result<BridgeResponse, BridgeError>>;
}

/// Where a bridge puts what arrived. Waiting on it holds the platform back.
pub trait Sink: Send + Sync {
    /// `offset` is the platform's own place in its queue, stored once the
    /// message is taken: the bridge resumes from it.
    fn take(&self, message: Inbound, offset: String) -> BoxFuture<'_, Result<(), BridgeError>>;
}

pub type InboundSink = Arc<dyn Sink>;

/// One channel a bridge works for.
#[derive(Clone)]
pub struct BridgeCx {
    channel: StandingId,
    /// Where the last message taken stood, or none before the first.
    offset: Option<String>,
    sender: Arc<dyn Sender>,
}

impl BridgeCx {
    pub fn new(channel: StandingId, offset: Option<String>, sender: Arc<dyn Sender>) -> Self {
        Self {
            channel,
            offset,
            sender,
        }
    }

    pub fn offset(&self) -> Option<&str> {
        self.offset.as_deref()
    }

    /// Sends one request with this channel's token attached.
    pub fn send(
        &self,
        request: BridgeRequest,
    ) -> BoxFuture<'_, Result<BridgeResponse, BridgeError>> {
        self.sender.send(self.channel, request)
    }
}

/// One chat platform. Every method is callable through `dyn`.
pub trait ChatBridge: Send + Sync {
    fn platform(&self) -> Platform;
    fn transport(&self) -> Transport;
    /// Carries one channel's messages in until the channel ends.
    fn run<'a>(
        &'a self,
        cx: &'a BridgeCx,
        sink: InboundSink,
    ) -> BoxFuture<'a, Result<(), BridgeError>>;
    fn parse_push(&self, raw: &RawPush) -> Result<Vec<Inbound>, BridgeError>;
    fn send<'a>(
        &'a self,
        cx: &'a BridgeCx,
        out: Outbound,
    ) -> BoxFuture<'a, Result<Delivered, BridgeError>>;
}
