// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! WhatsApp, by its Business Cloud API: Meta posts what is written to the
//! number to this home, signed, and what the bot says goes by the Graph API.
//!
//! The access token goes in a header of every request, and this crate never
//! holds it: it says where, and the gateway has it put there. Nor does it
//! check a signature: it says where that is, and is handed what was signed.
#![forbid(unsafe_code)]

mod wire;

use prima::chat::{
    Base, BridgeCx, BridgeError, BridgeRequest, ChatBridge, Credential, Delivered, InboundSink,
    Need, Outbound, Platform, Pushed, RawPush, Signed, Transport, pieces,
};
use prima::dest::Method;
use prima::json;
use prima::task::BoxFuture;
use prima::teller::{Placement, Template};

/// Where Meta's Graph API is.
pub const API: &str = "https://graph.facebook.com/";

/// The version of it this bridge speaks.
const VERSION: &str = "v27.0";

/// How Meta signs what it posts, with the app's own secret.
const SIGNED: Signed = Signed {
    header: "x-hub-signature-256",
    prefix: "sha256=",
};

pub struct WhatsApp {
    base: Base,
}

impl WhatsApp {
    /// The Graph API at `base`: `https://graph.facebook.com/`, or a server
    /// of one's own that speaks it.
    pub const fn new(base: Base) -> Self {
        Self { base }
    }
}

impl ChatBridge for WhatsApp {
    fn platform(&self) -> Platform {
        Platform::WhatsApp
    }

    fn transport(&self) -> Transport {
        Transport::Webhook(SIGNED)
    }

    /// Every number has a path of its own, and one stands here for them all.
    fn needs(&self) -> Vec<Need> {
        // Which number it sends from comes with a chat, and is not known
        // before there is one.
        vec![Need {
            with: Credential::Bot,
            to: self.base.takes(Method::Post, Some(VERSION)),
        }]
    }

    /// There is nothing to ask for: Meta posts it.
    fn run<'a>(
        &'a self,
        _cx: &'a BridgeCx,
        _sink: InboundSink,
    ) -> BoxFuture<'a, Result<(), BridgeError>> {
        Box::pin(async { Err(BridgeError::Malformed) })
    }

    fn parse_push(&self, raw: &RawPush) -> Result<Vec<Pushed>, BridgeError> {
        wire::pushed(&raw.body)
    }

    /// Sends `out`, in as many messages as it takes, and answers the last,
    /// which has its buttons. Once one of them has gone, whatever stops the
    /// rest is said to have left it uncertain: the whole is not sent again.
    /// WhatsApp shows a few characters as markup whoever writes them, and
    /// has no way to say otherwise.
    fn send<'a>(
        &'a self,
        cx: &'a BridgeCx,
        out: Outbound,
    ) -> BoxFuture<'a, Result<Delivered, BridgeError>> {
        Box::pin(async move {
            let (number, whom) = wire::parties(&out.chat).ok_or(BridgeError::Refused)?;
            let template = Template::parse("Bearer {}").map_err(|_| BridgeError::Malformed)?;
            let url = self.base.at(&format!("{VERSION}/{number}/messages"));
            // One with nothing in it is no message.
            let mut delivered = Err(BridgeError::Refused);
            let most = if out.buttons.is_empty() {
                wire::MAX_MESSAGE_CHARS
            } else {
                wire::MAX_CARD_CHARS
            };
            let text = out.text();
            let texts = pieces(&text, most, |_| 1);
            for (nth, text) in texts.iter().enumerate() {
                let is_last = nth + 1 == texts.len();
                let buttons = if is_last { &out.buttons[..] } else { &[] };
                let message = wire::message(whom, text, buttons);
                let request = BridgeRequest {
                    method: Method::Post,
                    url: url.clone(),
                    headers: vec![("content-type".to_owned(), "application/json".to_owned())],
                    body: json::write(&message).into_bytes(),
                    credential: Credential::Bot,
                    placement: Placement::Header {
                        name: "authorization".to_owned(),
                        template: template.clone(),
                    },
                };
                let sent = cx.send(request).await;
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
