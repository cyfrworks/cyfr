// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Telegram, by its Bot API: it asks for new messages and holds the request
//! open until there are some.
//!
//! The bot's token goes in the path of every request, and this crate never
//! holds it: it says where, and the gateway has it put there.
#![forbid(unsafe_code)]

mod wire;

use std::fmt;

use prima::chat::{
    BridgeCx, BridgeError, BridgeRequest, ChatBridge, Delivered, Inbound, InboundSink, Outbound,
    Platform, RawPush, Transport,
};
use prima::dest::Method;
use prima::json::{self, Value, object};
use prima::task::BoxFuture;
use prima::teller::{Placement, Template};

/// Where Telegram answers its bots.
pub const API: &str = "https://api.telegram.org/";

/// How long Telegram holds a request for new messages open.
const POLL_SECONDS: u64 = 25;

/// A base URL that is not `https`, a host and perhaps a port, and `/`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct InvalidBase;

impl fmt::Display for InvalidBase {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("not an https address that ends in its first slash")
    }
}

impl std::error::Error for InvalidBase {}

pub struct Telegram {
    base: String,
}

impl Telegram {
    /// The Bot API at `base`: `https://api.telegram.org/`, or a server of
    /// one's own that speaks it.
    pub fn new(base: String) -> Result<Self, InvalidBase> {
        let authority = base.strip_prefix("https://");
        let authority = authority.and_then(|rest| rest.strip_suffix('/'));
        let named = |b: u8| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-' | b':');
        match authority {
            Some(authority) if !authority.is_empty() && authority.bytes().all(named) => {
                Ok(Self { base })
            }
            _ => Err(InvalidBase),
        }
    }

    /// Calls `method` of the Bot API with `body`, and answers its result.
    async fn call(
        &self,
        cx: &BridgeCx,
        method: &'static str,
        body: &Value,
    ) -> Result<Value, BridgeError> {
        let template = Template::parse(&format!("/bot{{}}/{method}"));
        let request = BridgeRequest {
            method: Method::Post,
            url: self.base.clone(),
            headers: vec![("content-type".to_owned(), "application/json".to_owned())],
            body: json::write(body).into_bytes(),
            placement: Placement::Path {
                template: template.map_err(|_| BridgeError::Malformed)?,
            },
        };
        wire::result(&cx.send(request).await?)
    }
}

impl ChatBridge for Telegram {
    fn platform(&self) -> Platform {
        Platform::Telegram
    }

    fn transport(&self) -> Transport {
        Transport::Poll
    }

    /// Asks for messages, one batch after another, and hands each on in
    /// Telegram's own order. A batch is confirmed by the next request, which
    /// names the place after the last message taken. It ends as soon as a
    /// request or a message is not taken: whoever carries the channel knows
    /// when to begin again.
    fn run<'a>(
        &'a self,
        cx: &'a BridgeCx,
        sink: InboundSink,
    ) -> BoxFuture<'a, Result<(), BridgeError>> {
        Box::pin(async move {
            let mut offset = cx.offset().map(wire::offset).transpose()?;
            loop {
                let asked = object([
                    ("timeout", POLL_SECONDS.into()),
                    ("allowed_updates", Value::List(vec!["message".into()])),
                ]);
                let asked = wire::after(asked, offset);
                let batch = self.call(cx, "getUpdates", &asked).await?;
                for update in wire::updates(&batch)? {
                    let next = update.id.checked_add(1).ok_or(BridgeError::Malformed)?;
                    if let Some(message) = update.message {
                        sink.take(message, next.to_string()).await?;
                    }
                    // One nobody is handed is passed by all the same.
                    offset = Some(next);
                }
            }
        })
    }

    /// Telegram posts nothing here: it is asked.
    fn parse_push(&self, _raw: &RawPush) -> Result<Vec<Inbound>, BridgeError> {
        Err(BridgeError::Malformed)
    }

    /// Sends `out`, in as many messages as it takes, and answers the last.
    /// Once one of them has gone, whatever stops the rest is said to have
    /// left it uncertain: the whole is not sent again.
    fn send<'a>(
        &'a self,
        cx: &'a BridgeCx,
        out: Outbound,
    ) -> BoxFuture<'a, Result<Delivered, BridgeError>> {
        Box::pin(async move {
            // One with nothing in it is no message.
            let mut delivered = Err(BridgeError::Malformed);
            for text in wire::messages(&out.body) {
                let message =
                    object([("chat_id", out.chat.as_str().into()), ("text", text.into())]);
                let sent = self.call(cx, "sendMessage", &message).await;
                delivered = match sent.and_then(|sent| wire::sent(&sent)) {
                    Ok(message) => Ok(Delivered { message }),
                    Err(_) if delivered.is_ok() => return Err(BridgeError::Uncertain),
                    Err(why) => return Err(why),
                };
            }
            delivered
        })
    }
}

#[cfg(test)]
mod tests;
