// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use prima::Refusal;
use prima::task::BoxFuture;
use sanctum::{Admitted, Repeat};

use crate::Opus;
use crate::ops::{
    ToolserverCall, ToolserverCallAnswer, ToolserverCreate, ToolserverCreateAnswer,
    ToolserverDelete, ToolserverDeleteAnswer, ToolserverHandlers, ToolserverList,
    ToolserverListAnswer, ToolserverUpdate, ToolserverUpdateAnswer,
};

impl ToolserverHandlers for Opus {
    fn call(
        &self,
        call: Admitted<ToolserverCall>,
    ) -> BoxFuture<'_, Result<ToolserverCallAnswer, Refusal>> {
        let _ = call;
        todo!()
    }

    fn create(
        &self,
        call: Admitted<ToolserverCreate>,
    ) -> BoxFuture<'_, Result<ToolserverCreateAnswer, Refusal>> {
        let _ = call;
        todo!()
    }

    fn create_repeat(
        &self,
        call: Repeat<ToolserverCreate>,
    ) -> BoxFuture<'_, Result<ToolserverCreateAnswer, Refusal>> {
        let _ = call;
        todo!()
    }

    fn delete(
        &self,
        call: Admitted<ToolserverDelete>,
    ) -> BoxFuture<'_, Result<ToolserverDeleteAnswer, Refusal>> {
        let _ = call;
        todo!()
    }

    fn list(
        &self,
        call: Admitted<ToolserverList>,
    ) -> BoxFuture<'_, Result<ToolserverListAnswer, Refusal>> {
        let _ = call;
        todo!()
    }

    fn update(
        &self,
        call: Admitted<ToolserverUpdate>,
    ) -> BoxFuture<'_, Result<ToolserverUpdateAnswer, Refusal>> {
        let _ = call;
        todo!()
    }

    fn update_repeat(
        &self,
        call: Repeat<ToolserverUpdate>,
    ) -> BoxFuture<'_, Result<ToolserverUpdateAnswer, Refusal>> {
        let _ = call;
        todo!()
    }

    fn call_repeat(
        &self,
        call: Repeat<ToolserverCall>,
    ) -> BoxFuture<'_, Result<ToolserverCallAnswer, Refusal>> {
        let _ = call;
        todo!()
    }
}
