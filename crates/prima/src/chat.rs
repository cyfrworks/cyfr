// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The one shape a chat platform is spoken to in: a bridge turns its
//! platform's messages into `Inbound` and `Outbound` into its platform's.
//!
//! A bridge holds no credential. It names where a request goes, and
//! `BridgeCx` has the channel's token attached on the way out.

use std::fmt;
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

impl Platform {
    /// What a person calls it.
    pub const fn name(self) -> &'static str {
        match self {
            Self::Telegram => "Telegram",
        }
    }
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
#[derive(Clone, PartialEq, Eq)]
pub struct Inbound {
    /// The platform's own ids, as it writes them.
    pub chat: String,
    pub user: String,
    /// The same for the same message delivered twice.
    pub message: String,
    pub body: String,
}

impl fmt::Debug for Inbound {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "an inbound message of {} bytes", self.body.len())
    }
}

/// One message to a platform.
#[derive(Clone, PartialEq, Eq)]
pub struct Outbound {
    pub chat: String,
    pub body: String,
}

impl fmt::Debug for Outbound {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "an outbound message of {} bytes", self.body.len())
    }
}

/// What a platform said of a message it took.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Delivered {
    pub message: String,
}

/// A platform's delivery as it was posted, its signature verified.
#[derive(Clone, PartialEq, Eq)]
pub struct RawPush {
    pub body: Vec<u8>,
}

impl fmt::Debug for RawPush {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "a delivery of {} bytes", self.body.len())
    }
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
#[derive(Clone, PartialEq, Eq)]
pub struct BridgeRequest {
    pub method: Method,
    pub url: String,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
    pub placement: Placement,
}

impl fmt::Debug for BridgeRequest {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "a {:?} of {} bytes", self.method, self.body.len())
    }
}

#[derive(Clone, PartialEq, Eq)]
pub struct BridgeResponse {
    pub status: u16,
    pub body: Vec<u8>,
}

impl fmt::Debug for BridgeResponse {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "a {} of {} bytes", self.status, self.body.len())
    }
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

/// One channel, by whose right to its bot's token a bridge works.
#[derive(Clone)]
pub struct BridgeCx {
    channel: StandingId,
    /// Where the last message taken from the bot's queue stood, or none
    /// before the first.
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
    /// Carries in what is written to the bot of a channel, in whichever of
    /// its chats, until that channel ends. A platform keeps one queue for a
    /// bot, so there is one of these for it at a time.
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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::teller::Template;

    #[test]
    fn nothing_a_bridge_carries_prints_what_it_says() {
        let said = || "between us".to_owned();
        let inbound = Inbound {
            chat: "1".into(),
            user: "2".into(),
            message: "3".into(),
            body: said(),
        };
        let outbound = Outbound {
            chat: "1".into(),
            body: said(),
        };
        let push = RawPush {
            body: said().into_bytes(),
        };
        let request = BridgeRequest {
            method: Method::Post,
            url: "https://api.telegram.org/between us".into(),
            headers: vec![("x".into(), said())],
            body: said().into_bytes(),
            placement: Placement::Path {
                template: Template::parse("/bot{}/sendMessage").unwrap(),
            },
        };
        let response = BridgeResponse {
            status: 200,
            body: said().into_bytes(),
        };
        for shown in [
            format!("{inbound:?}"),
            format!("{outbound:?}"),
            format!("{push:?}"),
            format!("{request:?}"),
            format!("{response:?}"),
        ] {
            // The bytes of a body are no way around it.
            assert!(
                !shown.contains("between") && !shown.contains("98, 101"),
                "{shown}"
            );
            assert!(shown.contains("10 bytes"), "{shown}");
        }
    }
}
