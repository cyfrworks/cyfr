// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a stream's owner answers with, and what a body in flight is read
//! from.

use std::pin::pin;
use std::sync::Arc;
use std::task::Poll;

use prima::task::{BoxFuture, Token};
use prima::{Reason, Refusal, Seq};
use serde::Serialize;
use serde_json::value::RawValue;

/// Items in order, one for each asking.
pub trait Items<T>: Send {
    /// The next, or none once there will be no more.
    fn next(&mut self) -> BoxFuture<'_, Option<T>>;
}

/// An open sequence of `T`. Dropping it ends it.
pub struct Source<T>(Box<dyn Items<T>>);

impl<T> Source<T> {
    pub fn new(items: impl Items<T> + 'static) -> Self {
        Self(Box::new(items))
    }

    pub async fn next(&mut self) -> Option<T> {
        self.0.next().await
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
        Source::new(AsJson(self))
    }
}

/// A sequence that a token ends.
struct Until<T> {
    items: Source<T>,
    ended: Token,
}

impl<T: Send> Items<T> for Until<T> {
    fn next(&mut self) -> BoxFuture<'_, Option<T>> {
        let Self { items, ended } = self;
        Box::pin(async move {
            let (mut over, mut next) = (pin!(ended.cancelled()), items.0.next());
            // The end is looked at first: nothing is sent after it, however
            // much there still is.
            std::future::poll_fn(|cx| match over.as_mut().poll(cx) {
                Poll::Ready(()) => Poll::Ready(None),
                Poll::Pending => next.as_mut().poll(cx),
            })
            .await
        })
    }
}

impl<T: Send + 'static> Source<T> {
    /// The same until `ended` is cancelled, and then no more.
    pub fn until(self, ended: Token) -> Self {
        Self::new(Until { items: self, ended })
    }
}

/// `value` as a surface sends it.
pub(crate) fn as_json<T: Serialize>(value: &T) -> Result<Box<RawValue>, Refusal> {
    const UNWRITABLE: Reason = Reason::new("answer_unwritable");
    serde_json::value::to_raw_value(value)
        .map_err(|_| Refusal::new(prima::Class::Internal, UNWRITABLE, "Something went wrong."))
}
