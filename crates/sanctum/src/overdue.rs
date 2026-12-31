// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Every open card ends at its time, whoever is there to see it: whoever
//! waits at one is told that nobody answered, though no page is open.

use std::sync::Arc;

use arca::{Lane, StoreError, WallTime};
use prima::Refusal;
use prima::task::{Exit, Token};
use tokio::time::{Duration, sleep};

use crate::Core;
use crate::deck::{self, CARDS};

/// How long the home goes by one look at its clock while a card is open: a
/// machine that slept meanwhile has another time.
const LOOKS_EVERY: Duration = Duration::from_secs(1);

/// How many cards end in one commit.
const BATCH: u64 = 100;

/// When the first open card of the home has waited its time out, which may be
/// over. None where none is open.
pub(crate) async fn next(core: &Arc<Core>) -> Result<Option<WallTime>, Refusal> {
    let held = core.clone();
    let first = core
        .store
        .read(move |tx| Ok::<_, Refusal>(held.rows(tx).first_end()?));
    Ok(first.await?.map(WallTime))
}

/// Ends the cards whose time is over, and says how long the next one has. None
/// where none is open. A card that ends takes nothing on: it does though the
/// home's storage is depleted.
async fn ends(core: &Arc<Core>) -> Result<Option<Duration>, Refusal> {
    while let Some(first) = next(core).await? {
        let left = first.0.saturating_sub(core.store.now().0);
        if left > 0 {
            return Ok(Some(Duration::from_millis(left)));
        }
        let held = core.clone();
        let ended = core.store.write(Lane::Control, move |tx| {
            let (rows, now) = (held.rows_mut(tx), tx.now().0);
            for row in rows.cards_late(now, BATCH)? {
                deck::current(&rows, row, now)?;
            }
            Ok::<_, Refusal>(())
        });
        ended.await?;
    }
    Ok(None)
}

/// Ends each card at its time for as long as the home is open.
pub(crate) async fn watches(core: Arc<Core>, token: Token) -> Exit {
    let mut changed = core.store.signal(CARDS);
    let looks = async {
        loop {
            // Marked as seen before the rows are read: a card that is raised
            // meanwhile is found on the next look.
            changed.borrow_and_update();
            match ends(&core).await {
                // A home that is no longer this process's has another that looks.
                Err(why) if why == Refusal::from(StoreError::NotOwner) => return Exit::Done,
                Err(_) => sleep(LOOKS_EVERY).await,
                Ok(None) => {
                    if changed.changed().await.is_err() {
                        return Exit::Done;
                    }
                }
                Ok(Some(left)) => sleep(left.min(LOOKS_EVERY)).await,
            }
        }
    };
    tokio::select! {
        biased;
        () = token.cancelled() => Exit::Done,
        done = looks => done,
    }
}
