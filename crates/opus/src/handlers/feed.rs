// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use prima::task::BoxFuture;
use prima::{Refusal, Seq};
use sanctum::{Admitted, Event, Grant, Source};

use crate::Opus;
use crate::ops::{
    FeedDelete, FeedDeleteAnswer, FeedHandlers, FeedInspect, FeedInspectAnswer, FeedList,
    FeedListAnswer, FeedPause, FeedPauseAnswer, FeedResume, FeedResumeAnswer, FeedSet,
    FeedSetAnswer, FeedValues, feed,
};

impl FeedHandlers for Opus {
    fn delete(
        &self,
        call: Admitted<FeedDelete>,
    ) -> BoxFuture<'_, Result<FeedDeleteAnswer, Refusal>> {
        Box::pin(async move { self.feeds().delete(call).await })
    }

    fn inspect(
        &self,
        call: Admitted<FeedInspect>,
    ) -> BoxFuture<'_, Result<FeedInspectAnswer, Refusal>> {
        Box::pin(async move { self.feeds().inspect(call).await })
    }

    fn list(&self, call: Admitted<FeedList>) -> BoxFuture<'_, Result<FeedListAnswer, Refusal>> {
        Box::pin(async move { self.feeds().list(call).await })
    }

    fn pause(&self, call: Admitted<FeedPause>) -> BoxFuture<'_, Result<FeedPauseAnswer, Refusal>> {
        Box::pin(async move { self.feeds().pause(call).await })
    }

    fn resume(
        &self,
        call: Admitted<FeedResume>,
    ) -> BoxFuture<'_, Result<FeedResumeAnswer, Refusal>> {
        Box::pin(async move { self.feeds().resume(call).await })
    }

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
