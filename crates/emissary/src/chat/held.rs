// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A socket as its bridge has it: for as long as the right it was opened by
//! is the channel's.

use std::time::Duration;

use prima::StandingId;
use prima::chat::{BridgeError, Came, Credential, Socket};
use prima::task::BoxFuture;
use sanctum::cards::{Allowed, Attaches};
use sanctum::{CHANNELS, VAULT};
use tokio::sync::watch;
use tokio::time::{Instant, sleep_until, timeout};

use super::LOOK_AGAIN;
use super::sends::Attached;
use super::socket::Open;

/// How long a platform has to take that its socket closes.
const LEAVES_WITHIN: Duration = Duration::from_secs(1);

/// The right of a channel to one of its tokens, as it was when a socket was
/// asked for. A token that was entered again is another.
pub(super) struct Right {
    by: Attached,
    channel: StandingId,
    with: Credential,
    of: Option<Attaches>,
    /// What rises when it may have ended.
    vault: watch::Receiver<u64>,
    channels: watch::Receiver<u64>,
}

impl Right {
    /// The leave of `channel` to the token of `with`, and the right that is.
    pub(super) async fn asked(
        by: &Attached,
        channel: StandingId,
        with: Credential,
    ) -> Result<(Allowed, Self), BridgeError> {
        let store = by.home.sanctum.store();
        // Watched before it is asked: whatever changes after that is seen.
        let (vault, channels) = (store.signal(VAULT), store.signal(CHANNELS));
        let allowed = by.allowed(channel, with).await?;
        let right = Self {
            by: by.clone(),
            channel,
            with,
            of: allowed.attaches(),
            vault,
            channels,
        };
        Ok((allowed, right))
    }

    /// Whether it is the right that `attaches` a token.
    pub(super) fn attaches(&self, attaches: Attaches) -> bool {
        self.of == Some(attaches)
    }

    /// Asks for it again. It has ended where the channel has another by now
    /// as well.
    async fn stands(&mut self) -> Result<(), BridgeError> {
        // Marked as seen before the rows are read.
        self.vault.borrow_and_update();
        self.channels.borrow_and_update();
        let allowed = self.by.allowed(self.channel, self.with).await?;
        let is_same = allowed.attaches() == self.of;
        is_same.then_some(()).ok_or(BridgeError::Ended)
    }

    /// Answers once something has changed that may have ended it.
    async fn changes(&mut self) {
        tokio::select! {
            _ = self.vault.changed() => {}
            _ = self.channels.changed() => {}
        }
    }
}

/// An open socket, and the right it was opened by.
pub(super) struct Held {
    open: Open,
    right: Right,
    /// Until when that is known to stand, unless something changes. None
    /// while it is not known.
    known: Option<Instant>,
}

impl Held {
    pub(super) fn new(open: Open, right: Right) -> Self {
        // It may have ended while the platform took its time to answer.
        Self {
            open,
            right,
            known: None,
        }
    }

    /// What comes next, while the right stands. Nothing is handed on while
    /// that is not known, and the socket is closed once it has ended.
    async fn came(&mut self) -> Result<Came, BridgeError> {
        loop {
            let Some(until) = self.known else {
                if let Err(why) = self.right.stands().await {
                    let _ = timeout(LEAVES_WITHIN, self.open.leaves()).await;
                    return Err(why);
                }
                self.known = Some(Instant::now() + LOOK_AGAIN);
                continue;
            };
            tokio::select! {
                biased;
                () = self.right.changes() => self.known = None,
                () = sleep_until(until) => self.known = None,
                came = self.open.next() => return came,
            }
        }
    }
}

impl Socket for Held {
    fn next(&mut self) -> BoxFuture<'_, Result<Came, BridgeError>> {
        Box::pin(self.came())
    }

    fn say(&mut self, text: String) -> BoxFuture<'_, Result<(), BridgeError>> {
        self.open.say(text)
    }

    /// The token goes in here, however long after the socket was asked for:
    /// the leave to it is asked for now.
    fn identifies(&mut self) -> BoxFuture<'_, Result<(), BridgeError>> {
        Box::pin(async {
            self.right.stands().await?;
            self.open.identifies().await
        })
    }

    fn beats(&mut self, every: Duration) {
        self.open.beats(every);
    }
}
