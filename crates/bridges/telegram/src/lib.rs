// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Telegram, by its Bot API: it asks for new messages and holds the request
//! open until there are some.
//!
//! The bot's token goes in the path of every request, and this crate never
//! holds it: it says where, and the gateway has it put there.
#![forbid(unsafe_code)]

mod wire;

use prima::chat::{
    Base, BridgeCx, BridgeError, BridgeRequest, ChatBridge, Credential, Delivered, InboundSink,
    Need, Outbound, Platform, Pushed, RawPush, Transport, pieces,
};
use prima::dest::Method;
use prima::json::{self, Value, object};
use prima::task::BoxFuture;
use prima::teller::{Placement, Template};

/// Where Telegram answers its bots.
pub const API: &str = "https://api.telegram.org/";

/// How long Telegram holds a request for new messages open.
const POLL_SECONDS: u64 = 25;

pub struct Telegram {
    base: Base,
}

impl Telegram {
    /// The Bot API at `base`: `https://api.telegram.org/`, or a server of
    /// one's own that speaks it.
    pub const fn new(base: Base) -> Self {
        Self { base }
    }

    /// Calls `method` of the Bot API with `body`, and answers its result.
    async fn call(
        &self,
        cx: &BridgeCx,
        method: &'static str,
        body: &Value,
    ) -> Result<Value, BridgeError> {
        let request = self.request(method, body)?;
        wire::result(&cx.send(request).await?)
    }

    fn request(&self, method: &'static str, body: &Value) -> Result<BridgeRequest, BridgeError> {
        let template = Template::parse(&format!("/bot{{}}/{method}"));
        Ok(BridgeRequest {
            method: Method::Post,
            url: self.base.as_str().to_owned(),
            headers: vec![("content-type".to_owned(), "application/json".to_owned())],
            body: json::write(body).into_bytes(),
            credential: Credential::Bot,
            placement: Placement::Path {
                template: template.map_err(|_| BridgeError::Malformed)?,
            },
        })
    }
}

impl ChatBridge for Telegram {
    fn platform(&self) -> Platform {
        Platform::Telegram
    }

    fn transport(&self) -> Transport {
        Transport::Poll
    }

    /// The token is in the path, so one that is held to some paths goes to
    /// none of the bot's.
    fn needs(&self) -> Vec<Need> {
        vec![Need {
            with: Credential::Bot,
            to: self.base.takes(Method::Post, None),
        }]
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
                    (
                        "allowed_updates",
                        Value::List(vec!["message".into(), "callback_query".into()]),
                    ),
                ]);
                let asked = wire::with(asked, "offset", offset.map(Value::from));
                let batch = self.call(cx, "getUpdates", &asked).await?;
                for update in wire::updates(&batch)? {
                    let next = update.id.checked_add(1).ok_or(BridgeError::Malformed)?;
                    if let Some(message) = update.message {
                        sink.take(message, Some(next.to_string())).await?;
                    }
                    if let Some(press) = update.press {
                        // Whoever pressed it waits for this, and what comes
                        // of it is said in the chat: whether Telegram is
                        // told in time changes nothing.
                        let answers = object([("callback_query_id", press.as_str().into())]);
                        cx.tells(self.request("answerCallbackQuery", &answers)?);
                    }
                    // One nobody is handed is passed by all the same.
                    offset = Some(next);
                }
            }
        })
    }

    /// Telegram posts nothing here: it is asked.
    fn parse_push(&self, _raw: &RawPush) -> Result<Vec<Pushed>, BridgeError> {
        Err(BridgeError::Malformed)
    }

    /// Sends `out`, in as many messages as it takes, and answers the last,
    /// which has its buttons. Once one of them has gone, whatever stops the
    /// rest is said to have left it uncertain: the whole is not sent again.
    /// No text is said to be marked up, so all of it is shown as it is.
    fn send<'a>(
        &'a self,
        cx: &'a BridgeCx,
        out: Outbound,
    ) -> BoxFuture<'a, Result<Delivered, BridgeError>> {
        Box::pin(async move {
            // One with nothing in it is no message.
            let mut delivered = Err(BridgeError::Refused);
            let text = out.text();
            let texts = pieces(&text, wire::MAX_MESSAGE_UNITS, char::len_utf16);
            for (nth, text) in texts.iter().enumerate() {
                let is_last = nth + 1 == texts.len();
                let message = object([
                    ("chat_id", wire::chat(&out.chat)?),
                    ("text", (*text).into()),
                    // Or Telegram itself opens every address in it, a card's
                    // link to its person's own home among them.
                    (
                        "link_preview_options",
                        object([("is_disabled", Value::Bool(true))]),
                    ),
                ]);
                let buttons = wire::keyboard(&out.buttons).filter(|_| is_last);
                let message = wire::with(message, "reply_markup", buttons);
                let sent = self.call(cx, "sendMessage", &message).await;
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
