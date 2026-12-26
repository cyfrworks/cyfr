// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A stream of what rows say, and say after each change.

use std::collections::VecDeque;

use arca::{Head, Store};
use prima::task::BoxFuture;
use prima::{Refusal, Seq};
use sanctum::{Event, Items, Source};
use tokio::sync::watch::Receiver;

/// What one look finds: what rose after a place, in order, the place it
/// looked up to, and whether there is more there already.
pub(crate) struct Look<T> {
    pub(crate) events: Vec<Event<T>>,
    pub(crate) upto: Seq,
    pub(crate) more: bool,
}

type Looks<T> = BoxFuture<'static, Result<Look<T>, Refusal>>;

/// Each item once, in the order of its place.
struct Watch<T> {
    read: Box<dyn FnMut(Seq) -> Looks<T> + Send>,
    changed: [Receiver<u64>; 2],
    /// Everything up to here was looked at.
    after: Seq,
    more: bool,
    waiting: VecDeque<Event<T>>,
}

impl<T: Send> Items<Event<T>> for Watch<T> {
    fn next(&mut self) -> BoxFuture<'_, Option<Event<T>>> {
        Box::pin(async move {
            loop {
                if let Some(event) = self.waiting.pop_front() {
                    return Some(event);
                }
                if !self.more {
                    let [one, other] = &mut self.changed;
                    tokio::select! {
                        changed = one.changed() => changed.ok()?,
                        changed = other.changed() => changed.ok()?,
                    }
                }
                // What changes from here on is heard at the next turn.
                self.changed.iter_mut().for_each(Receiver::mark_unchanged);
                let look = (self.read)(self.after).await.ok()?;
                self.more = look.more;
                (self.waiting, self.after) = (look.events.into(), look.upto);
            }
        })
    }
}

/// What `read` finds after `after` now, and whenever one of `heads` rises. A
/// reader that may not read at all is told so before anything is sent.
pub(crate) async fn watch<T: Send + 'static>(
    store: &Store,
    heads: [Head; 2],
    after: Seq,
    mut read: impl FnMut(Seq) -> Looks<T> + Send + 'static,
) -> Result<Source<Event<T>>, Refusal> {
    let mut changed = heads.map(|head| store.signal(head));
    changed.iter_mut().for_each(Receiver::mark_unchanged);
    let look = read(after).await?;
    Ok(Source::new(Watch {
        read: Box::new(read),
        changed,
        after: look.upto,
        more: look.more,
        waiting: look.events.into(),
    }))
}
