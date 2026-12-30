// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Slack, by its Socket Mode: it is asked for the address of a socket, and
//! says over that what is written to the bot. What the bot says goes by the
//! Web API.
//!
//! The address is asked for with the app's own token and the bot speaks with
//! another. This crate holds neither: it says which goes where, and the
//! gateway has it put there. The address lets whoever has it in, and is said
//! to nobody but the gateway.
#![forbid(unsafe_code)]

mod wire;

use prima::chat::{
    Base, BridgeCx, BridgeError, BridgeRequest, Came, ChatBridge, Credential, Delivered,
    InboundSink, Need, Outbound, Platform, Pushed, RawPush, Socket, SocketRequest, Transport,
    pieces,
};
use prima::dest::Method;
use prima::json::{self, Value};
use prima::task::BoxFuture;
use prima::teller::{Placement, Template};

use wire::Heard;

/// Where Slack's Web API is. Its sockets are at hosts below the same.
pub const API: &str = "https://slack.com/";

/// The methods of the Web API that a chat is carried by.
const SAYS: &str = "chat.postMessage";
const OPENS: &str = "apps.connections.open";

const JSON: &str = "application/json; charset=utf-8";
const FORM: &str = "application/x-www-form-urlencoded";

pub struct Slack {
    base: Base,
}

impl Slack {
    /// The Web API at `base`: `https://slack.com/`, or a server of one's own
    /// that speaks it.
    pub const fn new(base: Base) -> Self {
        Self { base }
    }

    /// Calls `method` of the Web API with `body`, if there is any, and
    /// answers what it says.
    async fn call(
        &self,
        cx: &BridgeCx,
        (method, credential): (&'static str, Credential),
        body: Option<&Value>,
    ) -> Result<Value, BridgeError> {
        let template = Template::parse("Bearer {}").map_err(|_| BridgeError::Malformed)?;
        let content_type = if body.is_some() { JSON } else { FORM };
        let request = BridgeRequest {
            method: Method::Post,
            url: self.base.at(&format!("api/{method}")),
            headers: vec![("content-type".to_owned(), content_type.to_owned())],
            body: body.map(json::write).unwrap_or_default().into_bytes(),
            credential,
            placement: Placement::Header {
                name: "authorization".to_owned(),
                template,
            },
        };
        wire::result(&cx.send(request).await?)
    }

    /// A new socket. Slack makes each one's address for it alone.
    async fn connects(&self, cx: &BridgeCx) -> Result<Box<dyn Socket>, BridgeError> {
        let opener = (OPENS, Credential::Opener);
        let opened = self.call(cx, opener, None).await?;
        let url = opened.get("url").and_then(Value::as_text);
        let request = SocketRequest::Alone {
            url: url.ok_or(BridgeError::Malformed)?.to_owned(),
            near: self.base.clone(),
        };
        cx.open(request).await
    }
}

impl ChatBridge for Slack {
    fn platform(&self) -> Platform {
        Platform::Slack
    }

    fn transport(&self) -> Transport {
        Transport::Socket
    }

    fn needs(&self) -> Vec<Need> {
        let calls = |with, method: &str| Need {
            with,
            to: self
                .base
                .takes(Method::Post, Some(&format!("api/{method}"))),
        };
        vec![
            calls(Credential::Bot, SAYS),
            calls(Credential::Opener, OPENS),
        ]
    }

    /// Hands on what comes over one socket after another. Slack is told that
    /// it was heard once it was taken, and says it again where it is not
    /// told so. It keeps no place to go on from: whatever nobody was told of
    /// comes by itself.
    fn run<'a>(
        &'a self,
        cx: &'a BridgeCx,
        sink: InboundSink,
    ) -> BoxFuture<'a, Result<(), BridgeError>> {
        Box::pin(async move {
            let mut socket = self.connects(cx).await?;
            // Whether this one was any use. One that was not is no reason to
            // ask for the next at once.
            let mut is_greeted = false;
            loop {
                let text = match socket.next().await? {
                    Came::Text(text) => text,
                    Came::Beat => continue,
                    Came::Closed(_) => return Err(BridgeError::Unavailable),
                };
                match wire::heard(&text)? {
                    Heard::Hello => is_greeted = true,
                    Heard::Envelope { id, message } => {
                        if let Some(message) = message {
                            sink.take(message, None).await?;
                        }
                        socket.say(wire::acknowledges(&id)).await?;
                    }
                    // The next is there before this one is let go of.
                    Heard::Refresh if is_greeted => {
                        socket = self.connects(cx).await?;
                        is_greeted = false;
                    }
                    Heard::Refresh | Heard::TurnedAway => return Err(BridgeError::Unavailable),
                    // Its person turned Socket Mode off.
                    Heard::Disabled => return Err(BridgeError::Unauthorized),
                    Heard::Other => {}
                }
            }
        })
    }

    /// Slack posts nothing here: it says it over the socket.
    fn parse_push(&self, _raw: &RawPush) -> Result<Vec<Pushed>, BridgeError> {
        Err(BridgeError::Malformed)
    }

    /// Sends `out`, in as many messages as it takes, and answers the last,
    /// which has its buttons and its link. Once one of them has gone,
    /// whatever stops the rest is said to have left it uncertain: the whole
    /// is not sent again.
    fn send<'a>(
        &'a self,
        cx: &'a BridgeCx,
        out: Outbound,
    ) -> BoxFuture<'a, Result<Delivered, BridgeError>> {
        Box::pin(async move {
            // One with nothing in it is no message.
            let mut delivered = Err(BridgeError::Refused);
            let is_card = !out.buttons.is_empty() || out.link.is_some();
            let texts = if is_card {
                pieces(&out.body, wire::MAX_BLOCK_CHARS, |_| 1)
            } else {
                pieces(&out.body, wire::MAX_MESSAGE_CHARS, wire::escaped_len)
            };
            for (nth, text) in texts.iter().enumerate() {
                let with = (is_card && nth + 1 == texts.len()).then_some(&out);
                let message = wire::message(&out.chat, text, with);
                let bot = (SAYS, Credential::Bot);
                let sent = self.call(cx, bot, Some(&message)).await;
                delivered = match sent.and_then(|sent| wire::sent(&sent)) {
                    Ok(message) => Ok(Delivered { message }),
                    // The rest is not said again, or all of it would be.
                    Err(why) if delivered.is_ok() && why != BridgeError::Refused => {
                        return Err(BridgeError::Uncertain);
                    }
                    Err(why) => return Err(why),
                };
            }
            delivered
        })
    }
}

#[cfg(test)]
mod tests;
