// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `thread.changes`: that a person's threads, or those they share, may not be
//! as they were. It never says what is another, nor whether anything is:
//! whoever hears it reads the lists again, by the right they have then.

use std::collections::VecDeque;
use std::sync::Arc;

use arca::{Head, ScopedRead, Store, Watch};
use prima::op::Projected;
use prima::task::BoxFuture;
use prima::{Refusal, ScopeId, Seq};
use sanctum::{Event, Grant, Items, SEAT_CHANGED, SHARED_THREADS, Source};

use crate::ops::ThreadChanges;
use crate::ops::thread::Lists;
use crate::tables::LISTED;

/// A count of the changes in the scopes its person's lists are of: their own
/// athanor, and each shared thread they have a seat in. Nothing is read to
/// make it.
struct Changes {
    store: Store,
    grant: Arc<Grant<ThreadChanges>>,
    /// Rises as they are given a seat or lose one: which threads there are is
    /// read again then, and at no other time.
    seats: Watch,
    /// Rises with every other change.
    lists: Watch,
    count: u64,
    seq: Seq,
    waiting: VecDeque<Projected<Lists>>,
}

impl Changes {
    /// Watches the scopes its person's lists are of, as they are now.
    async fn watches(&mut self) -> Result<(), Refusal> {
        let grant = self.grant.clone();
        let read = self.store.read(move |tx| {
            let own = grant.read(tx)?.scope();
            Ok::<_, Refusal>((own, grant.seats(tx)?))
        });
        let (own, threads) = read.await?;
        let there = threads.into_iter().map(ScopeId::Shared);
        let there = there.map(|thread| SHARED_THREADS.within(thread));
        let own = [LISTED, SHARED_THREADS].map(|head| head.within(own));
        self.lists.of(own.into_iter().chain(there));
        Ok(())
    }

    fn lists(&self) -> Lists {
        Lists { change: self.count }
    }

    /// Waits for the next change, with all there are by then. None once there
    /// is none to wait for.
    async fn changes(&mut self) -> Option<()> {
        let revoked = self.grant.revoked().clone();
        let (is_open, is_seat) = tokio::select! {
            () = revoked.cancelled() => return None,
            is_open = self.seats.rises() => (is_open, true),
            is_open = self.lists.rises() => (is_open, false),
        };
        if !is_open {
            return None;
        }
        // What happens in a thread before it is watched is before the number
        // that tells of it, as all that has risen by now.
        if is_seat || self.seats.has_risen() {
            self.watches().await.ok()?;
        }
        self.lists.has_risen();
        Some(())
    }
}

impl Items<Event<Projected<Lists>>> for Changes {
    fn next(&mut self) -> BoxFuture<'_, Option<Event<Projected<Lists>>>> {
        Box::pin(async move {
            if self.waiting.is_empty() {
                self.changes().await?;
                self.count += 1;
                self.waiting.push_back(Projected::Item {
                    refresh: false,
                    data: self.lists(),
                });
            }
            if self.grant.revoked().is_cancelled() {
                return None;
            }
            self.seq = Seq(self.seq.0 + 1);
            let (seq, data) = (self.seq, self.waiting.pop_front()?);
            Some(Event { seq, data })
        })
    }
}

/// A reader that was `after` some place already is told that it begins anew.
pub(crate) async fn open(
    store: &Store,
    grant: Grant<ThreadChanges>,
    after: Option<Seq>,
) -> Result<Source<Event<Projected<Lists>>>, Refusal> {
    let grant = Arc::new(grant);
    let held = grant.clone();
    let own = store.read(move |tx| Ok::<_, Refusal>(held.read(tx)?.scope()));
    let mut seats = store.watch();
    seats.of([Head::of(SEAT_CHANGED).within(own.await?)]);
    let mut changes = Changes {
        store: store.clone(),
        grant,
        seats,
        lists: store.watch(),
        count: 1,
        seq: after.unwrap_or_default(),
        waiting: after.map(|_| Projected::Resync {}).into_iter().collect(),
    };
    changes.watches().await?;
    let (at, data) = (store.now().0, changes.lists());
    let data = Projected::Item {
        refresh: true,
        data,
    };
    changes
        .waiting
        .extend([data, Projected::Snapshot { at, revision: 0 }]);
    Ok(Source::new(changes))
}
