// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use prima::task::BoxFuture;
use prima::{Refusal, Seq};
use sanctum::{Admitted, Event, Grant, Source};

use crate::Opus;
use crate::ops::{FeedHandlers, FeedSet, FeedSetAnswer, FeedValues, feed};

impl FeedHandlers for Opus {
    fn set(&self, call: Admitted<FeedSet>) -> BoxFuture<'_, Result<FeedSetAnswer, Refusal>> {
        Box::pin(async move { self.feeds().set(call).await })
    }

    fn values(
        &self,
        grant: Grant<FeedValues>,
        after: Option<Seq>,
    ) -> BoxFuture<'_, Result<Source<Event<feed::Value>>, Refusal>> {
        Box::pin(async move { self.feeds().values(grant, after).await })
    }
}
