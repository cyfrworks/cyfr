// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use prima::task::BoxFuture;
use prima::{Refusal, Seq};
use sanctum::{Admitted, Event, Grant, Source};

use crate::Opus;
use crate::ops::{FeedHandlers, FeedSet, FeedSetAnswer, FeedValues, feed};

impl FeedHandlers for Opus {
    fn set(&self, call: Admitted<FeedSet>) -> BoxFuture<'_, Result<FeedSetAnswer, Refusal>> {
        let _ = call;
        todo!()
    }

    fn values(
        &self,
        grant: Grant<FeedValues>,
        after: Option<Seq>,
    ) -> BoxFuture<'_, Result<Source<Event<feed::Value>>, Refusal>> {
        let _ = (grant, after);
        todo!()
    }
}
