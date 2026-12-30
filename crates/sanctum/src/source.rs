// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a stream's owner answers with, and what a body in flight is read
//! from.

use std::pin::pin;
use std::sync::Arc;
use std::task::{Poll, ready};

use prima::task::BoxFuture;
use prima::{Reason, Refusal, Seq};
use serde::Serialize;
use serde_json::value::RawValue;

use crate::gate::Ends;

/// Items in order, one for each asking.
pub trait Items<T>: Send {
    /// The next, or none once there will be no more.
    fn next(&mut self) -> BoxFuture<'_, Option<T>>;
}

/// An open sequence of `T`. Dropping it ends it.
pub struct Source<T> {
    items: Box<dyn Items<T>>,
    fresh: Option<Seq>,
}

impl<T> Source<T> {
    pub fn new(items: impl Items<T> + 'static) -> Self {
        Self {
            items: Box::new(items),
            fresh: None,
        }
    }

    /// The same, of which one that is opened from no place begins after `place`:
    /// whoever came back from an earlier one is sent what others are no more.
    pub fn fresh_after(self, place: Seq) -> Self {
        Self {
            fresh: Some(place),
            ..self
        }
    }

    /// The place one that is opened from none begins after, where its owner says.
    pub const fn fresh(&self) -> Option<Seq> {
        self.fresh
    }

    pub async fn next(&mut self) -> Option<T> {
        self.items.next().await
    }
}

/// One item of a stream and its place in it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Event<T> {
    pub seq: Seq,
    pub data: T,
}

/// A stream's items as JSON, for a surface that knows no owner's types.
struct AsJson<T>(Source<Event<T>>);

impl<T: Serialize + Send + 'static> Items<Event<Arc<RawValue>>> for AsJson<T> {
    fn next(&mut self) -> BoxFuture<'_, Option<Event<Arc<RawValue>>>> {
        Box::pin(async move {
            let Event { seq, data } = self.0.next().await?;
            // An item that cannot be written ends the stream: its reader
            // comes back for what it missed.
            let data = as_json(&data).ok()?.into();
            Some(Event { seq, data })
        })
    }
}

impl<T: Serialize + Send + 'static> Source<Event<T>> {
    pub fn into_json(self) -> Source<Event<Arc<RawValue>>> {
        let fresh = self.fresh;
        Source {
            fresh,
            ..Source::new(AsJson(self))
        }
    }
}

/// A sequence that ends with the right it is read by.
struct Until<T> {
    items: Source<T>,
    ends: Ends,
}

impl<T: Send> Items<T> for Until<T> {
    fn next(&mut self) -> BoxFuture<'_, Option<T>> {
        let Self { items, ends } = self;
        Box::pin(async move {
            let (mut revoked, mut next) = (pin!(ends.revoked.cancelled()), items.items.next());
            std::future::poll_fn(|cx| {
                if revoked.as_mut().poll(cx).is_ready() || ends.have_come() {
                    return Poll::Ready(None);
                }
                let item = ready!(next.as_mut().poll(cx));
                // Asked again: the end may have come while the item was
                // looked for, and nothing goes out after it.
                Poll::Ready(item.filter(|_| !ends.have_come()))
            })
            .await
        })
    }
}

impl<T: Send + 'static> Source<T> {
    /// The same until `ends` come: no item goes out after. Whoever waits for
    /// one is told at once that the right is gone. Nobody wakes them at the
    /// session's own end, which is looked at when there is an item.
    pub(crate) fn until(self, ends: Ends) -> Self {
        let fresh = self.fresh;
        Self {
            fresh,
            ..Self::new(Until { items: self, ends })
        }
    }
}

/// `value` as a surface sends it.
pub(crate) fn as_json<T: Serialize>(value: &T) -> Result<Box<RawValue>, Refusal> {
    const UNWRITABLE: Reason = Reason::new("answer_unwritable");
    serde_json::value::to_raw_value(value)
        .map_err(|_| Refusal::new(prima::Class::Internal, UNWRITABLE, "Something went wrong."))
}
