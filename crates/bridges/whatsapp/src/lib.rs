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

use std::time::Duration;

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

/// How long Meta tries to deliver a message, and for how long it then posts
/// what became of it again to a home that does not answer.
const REPORTS_WITHIN: Duration = Duration::from_secs((30 + 7) * 24 * 60 * 60);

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

    fn reports_within(&self) -> Option<Duration> {
        Some(REPORTS_WITHIN)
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

    /// Sends `out`, in as many messages as it takes, of which the last has its
    /// buttons.
    /// WhatsApp shows a few characters as markup whoever writes them, and
    /// has no way to say otherwise.
    fn send<'a>(
        &'a self,
        cx: &'a BridgeCx,
        out: Outbound,
        taken: usize,
    ) -> BoxFuture<'a, Result<Delivered, BridgeError>> {
        Box::pin(async move {
            let (number, whom) = wire::parties(&out.chat).ok_or(BridgeError::Refused)?;
            let template = Template::parse("Bearer {}").map_err(|_| BridgeError::Malformed)?;
            let url = self.base.at(&format!("{VERSION}/{number}/messages"));
            let mut messages = Vec::new();
            let most = if out.buttons.is_empty() {
                wire::MAX_MESSAGE_CHARS
            } else {
                wire::MAX_CARD_CHARS
            };
            let text = self.platform().text(&out.body, out.link.as_deref());
            let texts = pieces(&text, most, |_| 1);
            for (nth, text) in texts.iter().enumerate().skip(taken) {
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
                match sent.and_then(|sent| wire::sent(&sent)) {
                    Ok(message) => messages.push(message),
                    Err(why) => return Delivered::of(messages, Some(why)),
                }
            }
            Delivered::of(messages, None)
        })
    }
}

#[cfg(test)]
mod tests;
