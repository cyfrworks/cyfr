// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A stream of what rows say, and say after each change.

use std::collections::VecDeque;

use arca::{Head, Store};
use prima::task::BoxFuture;
use prima::{Refusal, Seq};
use sanctum::{Event, Items, Source};
use tokio::sync::watch::Receiver;

/// What one look finds: what rose after a place, in order, and the place it
/// looked up to, which may be past the last of them.
pub(crate) struct Look<T> {
    pub(crate) events: Vec<Event<T>>,
    pub(crate) upto: Seq,
}

type Looks<T> = BoxFuture<'static, Result<Look<T>, Refusal>>;

/// Each item once, as its row stood when it was read: one that changed twice
/// between two looks is told of once.
struct Watch<T> {
    read: Box<dyn FnMut(Seq) -> Looks<T> + Send>,
    changed: Receiver<u64>,
    /// Everything up to here was looked at.
    after: Seq,
    waiting: VecDeque<Event<T>>,
}

impl<T: Send> Items<Event<T>> for Watch<T> {
    fn next(&mut self) -> BoxFuture<'_, Option<Event<T>>> {
        Box::pin(async move {
            loop {
                if let Some(event) = self.waiting.pop_front() {
                    return Some(event);
                }
                self.changed.changed().await.ok()?;
                // What changes from here on is heard at the next turn.
                self.changed.borrow_and_update();
                let look = (self.read)(self.after).await.ok()?;
                (self.waiting, self.after) = (look.events.into(), look.upto);
            }
        })
    }
}

/// What `read` finds after `after` now, and whenever `head` rises. A reader
/// that may not read at all is told so before anything is sent.
pub(crate) async fn watch<T: Send + 'static>(
    store: &Store,
    head: Head,
    after: Seq,
    mut read: impl FnMut(Seq) -> Looks<T> + Send + 'static,
) -> Result<Source<Event<T>>, Refusal> {
    let mut changed = store.signal(head);
    changed.borrow_and_update();
    let look = read(after).await?;
    Ok(Source::new(Watch {
        read: Box::new(read),
        changed,
        after: look.upto,
        waiting: look.events.into(),
    }))
}
