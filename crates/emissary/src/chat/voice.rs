// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a bot says in a chat.

use std::sync::Arc;
use std::time::Duration;

use prima::StandingId;
use prima::chat::{BridgeCx, BridgeError, ChatBridge, Delivered, Outbound};
use prima::task::Token;
use tokio::sync::Semaphore;
use tokio::time::{sleep, timeout};

use super::sends::Attached;
use super::{Backoff, FIRST_RETRY, Rights, Windows};
use crate::Home;

/// The most that goes on beside what a bot reads: replies, and answers to its
/// platform. While that is away no more of them pile up than this.
pub(super) const MAX_ASIDES: usize = 16;

/// How long a reply is tried for. What it is an answer to is long past then.
const REPLIED_WITHIN: Duration = Duration::from_secs(10 * 60);

/// Said in the place of what a platform will not take: a card it finds
/// something wrong with, or an answer.
pub(super) const NOT_TAKEN: &str =
    "Your CYFR has something for you that this chat did not take. Open CYFR to read it.";

/// What a bot says in the chats of one channel, by that channel's right to
/// its token.
#[derive(Clone)]
pub(super) struct Voice {
    pub(super) home: Arc<Home>,
    pub(super) bridge: Arc<dyn ChatBridge>,
    pub(super) windows: Arc<Windows>,
    pub(super) rights: Arc<Rights>,
    /// One for each thing that goes on beside.
    pub(super) asides: Arc<Semaphore>,
    pub(super) channel: StandingId,
    /// Cancelled once nothing more is to be said.
    pub(super) over: Token,
}

/// What became of a message.
pub(super) enum Went {
    /// The platform took it, or the first parts of it: its own ids of those,
    /// and when the chat's person had written last by then.
    Out {
        messages: Vec<String>,
        rest: Rest,
        wrote: u64,
    },
    /// The platform may have taken it.
    Unknown,
    /// The platform will not take it, however often it is asked.
    Refused { wrote: u64 },
    /// The platform takes it once the chat's person writes again.
    Later,
    /// The channel has ended: nothing more is said there.
    Over,
}

/// What became of the parts of a message after those the platform took.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Rest {
    /// There are none.
    Out,
    /// It may have taken more.
    Unknown,
    /// It did not take them, for this reason.
    Missing(BridgeError),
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

    /// What sends for its bridge.
    pub(super) fn sender(&self) -> Arc<Attached> {
        Arc::new(Attached {
            home: self.home.clone(),
            rights: self.rights.clone(),
            asides: self.asides.clone(),
            opener: Arc::default(),
        })
    }

    /// Says `body` in `chat`, as a task of its own: what comes in waits for
    /// nothing that goes out. One of too many at once is not said, and nor
    /// is one its platform does not take, or not for long.
    pub(super) fn replies(&self, chat: String, body: impl Into<String>) {
        let Ok(aside) = self.asides.clone().try_acquire_owned() else {
            return;
        };
        let out = text(chat, body);
        let (this, one) = (self.clone(), self.home.opened());
        let work = async move {
            let says = async {
                while this.may_write().await && matches!(this.delivers(&out, 0).await, Went::Later)
                {
                }
            };
            let _ = timeout(REPLIED_WITHIN, says).await;
            drop((aside, one));
        };
        self.home.tasks.effect("chat.reply", Box::pin(work));
    }

    /// Whether the platform lets the bot write there now, as far as is known.
    pub(super) fn is_shut(&self) -> bool {
        self.windows.of(self.channel).is_shut
    }

    /// Waits until the platform lets the bot write there. False once the
    /// channel has ended.
    pub(super) async fn may_write(&self) -> bool {
        let right = self.rights.of(self.channel);
        tokio::select! {
            () = self.over.cancelled() => false,
            () = right.cancelled() => false,
            () = self.windows.opened(self.channel) => !self.over.is_cancelled(),
        }
    }

    /// Waits a moment, before what failed is tried again. False once nothing
    /// more is to be said.
    pub(super) async fn waits(&self) -> bool {
        tokio::select! {
            () = self.over.cancelled() => false,
            () = sleep(FIRST_RETRY) => true,
        }
    }

    /// Has the platform take `out` but for its first `taken` parts, which it
    /// has, trying again while it took none of that and may. What is on its way is let go of as soon as the channel's right has
    /// ended. A home that closes waits for it.
    pub(super) async fn delivers(&self, out: &Outbound, taken: usize) -> Went {
        let mut backoff = Backoff::new();
        let right = self.rights.of(self.channel);
        while !self.over.is_cancelled() {
            let wrote = self.windows.of(self.channel).wrote;
            let cx = BridgeCx::new(self.channel, None, self.sender());
            let sent = tokio::select! {
                biased;
                () = right.cancelled() => return Went::Over,
                sent = self.bridge.send(&cx, out.clone(), taken) => sent,
            };
            let wait = match sent {
                Ok(Delivered { messages, missing }) => {
                    if missing == Some(BridgeError::CannotWriteNow) {
                        self.windows.shuts(self.channel, wrote);
                    }
                    let rest = match missing {
                        None => Rest::Out,
                        Some(BridgeError::Malformed | BridgeError::Uncertain) => Rest::Unknown,
                        Some(why) => Rest::Missing(why),
                    };
                    return Went::Out {
                        messages,
                        rest,
                        wrote,
                    };
                }
                Err(BridgeError::Refused) => return Went::Refused { wrote },
                // An answer that does not read says nothing of the message.
                Err(BridgeError::Malformed | BridgeError::Uncertain) => return Went::Unknown,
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
                () = right.cancelled() => return Went::Over,
                () = sleep(wait) => {}
            }
        }
        Went::Over
    }
}
