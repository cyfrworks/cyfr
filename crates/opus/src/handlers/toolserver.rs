// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use prima::Refusal;
use prima::task::BoxFuture;
use sanctum::{Admitted, Repeat};

use crate::ops::{
    ToolserverCall, ToolserverCallAnswer, ToolserverCheck, ToolserverCheckAnswer, ToolserverCreate,
    ToolserverCreateAnswer, ToolserverDelete, ToolserverDeleteAnswer, ToolserverHandlers,
    ToolserverInspect, ToolserverInspectAnswer, ToolserverList, ToolserverListAnswer,
    ToolserverUpdate, ToolserverUpdateAnswer,
};
use crate::{Opus, ToolServers};

impl ToolserverHandlers for Opus {
    fn call(
        &self,
        call: Admitted<ToolserverCall>,
    ) -> BoxFuture<'_, Result<ToolserverCallAnswer, Refusal>> {
        Box::pin(async move { self.tool_servers().call(call).await })
    }

    /// What the tool answered was given once and is kept nowhere.
    fn call_repeat(
        &self,
        call: Repeat<ToolserverCall>,
    ) -> BoxFuture<'_, Result<ToolserverCallAnswer, Refusal>> {
        drop(call);
        Box::pin(async { Err(Repeat::<ToolserverCall>::unanswerable()) })
    }

    fn check(
        &self,
        call: Admitted<ToolserverCheck>,
    ) -> BoxFuture<'_, Result<ToolserverCheckAnswer, Refusal>> {
        Box::pin(async move { self.tool_servers().check(call).await })
    }

    fn create(
        &self,
        call: Admitted<ToolserverCreate>,
    ) -> BoxFuture<'_, Result<ToolserverCreateAnswer, Refusal>> {
        Box::pin(async move {
            let kept = self.tool_servers().create(call).await?;
            Ok(ToolserverCreateAnswer::Created(kept))
        })
    }

    fn create_repeat(
        &self,
        call: Repeat<ToolserverCreate>,
    ) -> BoxFuture<'_, Result<ToolserverCreateAnswer, Refusal>> {
        Box::pin(self.sanctum.store().read(move |tx| {
            let kept = ToolServers::changed(&call.read(tx)?, &call)?;
            Ok(ToolserverCreateAnswer::Created(kept))
        }))
    }

    fn delete(
        &self,
        call: Admitted<ToolserverDelete>,
    ) -> BoxFuture<'_, Result<ToolserverDeleteAnswer, Refusal>> {
        Box::pin(async move {
            let server = self.tool_servers().delete(call).await?;
            Ok(ToolserverDeleteAnswer::Deleted { server })
        })
    }

    fn inspect(
        &self,
        call: Admitted<ToolserverInspect>,
    ) -> BoxFuture<'_, Result<ToolserverInspectAnswer, Refusal>> {
        Box::pin(self.sanctum.store().read(move |tx| {
            let rows = tx.athanor(&call.enter(tx)?);
            ToolServers::inspected(&rows, &call)
        }))
    }

    fn list(
        &self,
        call: Admitted<ToolserverList>,
    ) -> BoxFuture<'_, Result<ToolserverListAnswer, Refusal>> {
        Box::pin(self.sanctum.store().read(move |tx| {
            let rows = tx.athanor(&call.enter(tx)?);
            ToolServers::listed(&rows, &call)
        }))
    }

    fn update(
        &self,
        call: Admitted<ToolserverUpdate>,
    ) -> BoxFuture<'_, Result<ToolserverUpdateAnswer, Refusal>> {
        Box::pin(async move {
            let kept = self.tool_servers().update(call).await?;
            Ok(ToolserverUpdateAnswer::Updated(kept))
        })
    }

    fn update_repeat(
        &self,
        call: Repeat<ToolserverUpdate>,
    ) -> BoxFuture<'_, Result<ToolserverUpdateAnswer, Refusal>> {
        Box::pin(self.sanctum.store().read(move |tx| {
            let kept = ToolServers::changed(&call.read(tx)?, &call)?;
            Ok(ToolserverUpdateAnswer::Updated(kept))
        }))
    }
}
