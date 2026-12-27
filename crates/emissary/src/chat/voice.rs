// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a bot says in a chat.

use std::sync::Arc;

use prima::StandingId;
use prima::chat::{BridgeCx, BridgeError, ChatBridge, Outbound};
use prima::task::Token;
use tokio::time::sleep;

use super::sends::Attached;
use super::{Backoff, Windows};
use crate::Home;

/// What a bot says in the chats of one channel, by that channel's right to
/// its token.
#[derive(Clone)]
pub(super) struct Voice {
    pub(super) home: Arc<Home>,
    pub(super) bridge: Arc<dyn ChatBridge>,
    pub(super) windows: Arc<Windows>,
    pub(super) channel: StandingId,
    /// Cancelled once nothing more is to be said.
    pub(super) over: Token,
}

/// What became of a message.
pub(super) enum Went {
    /// The platform took it: its own id of it, and how often the chat's
    /// person had written by then.
    Out { message: String, wrote: u64 },
    /// The platform will not take it, or may have. It is not said again.
    Nowhere,
    /// The platform takes it once the chat's person writes again.
    Later,
    /// The channel has ended: nothing more is said there.
    Over,
}

/// A message of text alone.
pub(super) fn text(chat: String, body: impl Into<String>) -> Outbound {
    Outbound {
        chat,
        body: body.into(),
        buttons: Vec::new(),
        link: None,
    }
}

impl Voice {
    /// The same, until `over` as well.
    pub(super) fn until(&self, over: &Token) -> Self {
        Self {
            over: self.over.or(over),
            ..self.clone()
        }
    }

    /// Says `body` in `chat`, as a task of its own: what comes in waits for
    /// nothing that goes out.
    pub(super) fn replies(&self, chat: String, body: impl Into<String>) {
        let out = text(chat, body);
        let (this, one) = (self.clone(), self.home.opened());
        let work = async move {
            this.says(&out).await;
            drop(one);
        };
        self.home.tasks.effect("chat.reply", Box::pin(work));
    }

    /// Has the platform take `out`, however long it is until it may.
    pub(super) async fn says(&self, out: &Outbound) -> Went {
        loop {
            if !self.may_write().await {
                return Went::Over;
            }
            match self.delivers(out).await {
                Went::Later => {}
                went => return went,
            }
        }
    }

    /// Waits until the platform lets the bot write there. False once the
    /// channel has ended.
    pub(super) async fn may_write(&self) -> bool {
        tokio::select! {
            () = self.over.cancelled() => false,
            () = self.windows.opened(self.channel) => !self.over.is_cancelled(),
        }
    }

    /// Has the platform take `out`, trying again while it may.
    pub(super) async fn delivers(&self, out: &Outbound) -> Went {
        let mut backoff = Backoff::new();
        while !self.over.is_cancelled() {
            let wrote = self.windows.of(self.channel).wrote;
            let cx = BridgeCx::new(self.channel, None, Arc::new(Attached(self.home.clone())));
            let wait = match self.bridge.send(&cx, out.clone()).await {
                Ok(sent) => {
                    let message = sent.message;
                    return Went::Out { message, wrote };
                }
                Err(BridgeError::Malformed | BridgeError::Uncertain) => return Went::Nowhere,
                Err(BridgeError::Ended) => return Went::Over,
                Err(BridgeError::CannotWriteNow) => {
                    self.windows.shuts(self.channel, wrote);
                    return Went::Later;
                }
                Err(why @ (BridgeError::Unauthorized | BridgeError::Unavailable)) => {
                    backoff.after(why)
                }
            };
            tokio::select! {
                () = self.over.cancelled() => {}
                () = sleep(wait) => {}
            }
        }
        Went::Over
    }
}
