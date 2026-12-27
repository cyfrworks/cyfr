// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whether Opus has anything going on, and when it next has something to do
//! by itself: what `cyfrd` tells whoever may close a home that rests.

use arca::{HomeRead, WallTime};
use prima::Refusal;

use crate::Opus;
use crate::tables::{AT_WORK, FIRST_WAKE, OpusTables};
use crate::triggers::{Count, First};

/// When the first is due of what starts by itself, a schedule or a feed, and
/// of the offers of files that are open and the transfers that are not
/// through. What a tool server offers is asked for by whoever is there.
fn first(home: &HomeRead<'_, '_, OpusTables>) -> Result<Option<u64>, Refusal> {
    let first: Option<First> = home.one(FIRST_WAKE, ())?;
    Ok(first.and_then(|first| first.0))
}

impl Opus {
    /// Whether a run or a session of a program goes on, or something is due
    /// that was not begun yet, whatever keeps it from that.
    pub async fn is_busy(&self) -> Result<bool, Refusal> {
        let read = self.sanctum.store().read(|tx| {
            let home = tx.home::<OpusTables>();
            let at_work: Option<Count> = home.one(AT_WORK, ())?;
            let is_due = first(&home)?.is_some_and(|due| due <= tx.now().0);
            Ok(is_due || at_work.is_some_and(|count| count.0 > 0))
        });
        read.await
    }

    /// When Opus next has something to do though nobody asks it, which may
    /// have passed. None where nothing is due at any time.
    pub async fn next_wake(&self) -> Result<Option<WallTime>, Refusal> {
        let read = self.sanctum.store().read(|tx| {
            let first = first(&tx.home::<OpusTables>())?;
            Ok(first.map(WallTime))
        });
        read.await
    }
}
