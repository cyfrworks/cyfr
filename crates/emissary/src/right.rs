// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How long what is said to somebody may still be taken by them.
//!
//! Whatever a socket or a device's channel writes was read by a right, and is
//! theirs for as long as that right is. Once it is over they have one moment
//! left for what is on its way, and nothing said afterwards, not that the
//! right is over nor that the connection closes, gives them another.

use std::io;
use std::time::Duration;

use arca::Store;
use sanctum::Ends;
use tokio::sync::watch;
use tokio::time::{Instant, sleep, sleep_until};

use crate::kernel::reached;

/// How long the other side may take to take one thing that is said, and all
/// that is left once its connection closes.
pub(crate) const WRITE_WITHIN: Duration = Duration::from_secs(20);
/// How much longer it may take what is on its way, once the right that was
/// read by is over.
pub(crate) const REVOKED_WITHIN: Duration = Duration::from_secs(1);

/// Ready once `ends` have come, also where they moved meanwhile.
pub(crate) async fn over(store: &Store, ends: &Ends) {
    while !ends.have_come() {
        tokio::select! {
            () = ends.revoked.cancelled() => {}
            () = reached(store, ends.expires_at()) => {}
        }
    }
}

/// When a connection is over whatever it still has to say. It may come to be
/// earlier than it was, and never later.
#[derive(Default)]
pub(crate) struct Last(watch::Sender<Option<Instant>>);

impl Last {
    /// Leaves the connection `within` more, or what it had if that is less.
    pub(crate) fn leaves(&self, within: Duration) -> Instant {
        let at = Instant::now() + within;
        self.0
            .send_modify(|last| *last = Some(last.map_or(at, |last| last.min(at))));
        self.0.borrow().unwrap_or(at)
    }

    /// Ready once it has come.
    async fn comes(&self) {
        let mut last = self.0.subscribe();
        loop {
            let at = *last.borrow_and_update();
            let comes = async {
                match at {
                    Some(at) => sleep_until(at).await,
                    None => std::future::pending().await,
                }
            };
            tokio::select! {
                () = comes => return,
                // The sender is this very value's.
                _ = last.changed() => {}
            }
        }
    }
}

/// Has the other side take what `write` writes, which was read by the right
/// that ends with `by`. Fails where they do not take it for too long, or for
/// a moment once that right is over, or once `last` has come. A frame cannot
/// be broken off: whoever this fails for writes nothing more.
pub(crate) async fn takes(
    write: impl Future<Output = io::Result<()>>,
    by: Option<(&Store, &Ends)>,
    last: &Last,
) -> io::Result<()> {
    let let_go = async {
        match by {
            Some((store, ends)) => over(store, ends).await,
            None => std::future::pending().await,
        }
        sleep(REVOKED_WITHIN).await;
    };
    tokio::select! {
        wrote = write => return wrote,
        () = sleep(WRITE_WITHIN) => {}
        () = let_go => {}
        () = last.comes() => {}
    }
    Err(io::ErrorKind::TimedOut.into())
}

#[cfg(test)]
mod tests {
    use tokio::time::timeout;

    use super::*;

    const NEVER: Duration = Duration::from_secs(3_600);

    /// How long each of `writes` is waited for, one after the other, where
    /// every one but the last is taken after so long, and the last never.
    async fn waited(writes: &[u64], last: &Last) -> Vec<u128> {
        let mut waited = Vec::new();
        for ms in writes {
            let began = Instant::now();
            let write = async {
                sleep(Duration::from_millis(*ms)).await;
                Ok(())
            };
            let _ = timeout(NEVER, takes(write, None, last)).await.unwrap();
            waited.push(began.elapsed().as_millis());
        }
        waited
    }

    #[tokio::test(start_paused = true)]
    async fn the_end_of_a_right_leaves_one_moment_for_all_that_is_still_said() {
        let never = 3_000_000;
        let last = Last::default();
        assert_eq!(waited(&[500, never], &last).await, [500, 20_000]);
        // The rest of a frame, that the right is over, and the closing.
        last.leaves(REVOKED_WITHIN);
        assert_eq!(waited(&[400, 500, never], &last).await, [400, 500, 100]);
        // Nothing that comes after gives it another.
        last.leaves(REVOKED_WITHIN);
        last.leaves(WRITE_WITHIN);
        assert_eq!(waited(&[never], &last).await, [0]);
        // A socket that closes has as long as one frame has, and less once
        // its right is over as well.
        let last = Last::default();
        last.leaves(WRITE_WITHIN);
        assert_eq!(waited(&[15_000], &last).await, [15_000]);
        last.leaves(REVOKED_WITHIN);
        assert_eq!(waited(&[never], &last).await, [1_000]);
    }
}
