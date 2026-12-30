// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use prima::Refusal;
use prima::task::BoxFuture;
use sanctum::{Admitted, Repeat};

use crate::Opus;
use crate::ops::{
    ScheduleDelete, ScheduleDeleteAnswer, ScheduleHandlers, ScheduleInspect, ScheduleInspectAnswer,
    ScheduleList, ScheduleListAnswer, SchedulePause, SchedulePauseAnswer, ScheduleResume,
    ScheduleResumeAnswer, ScheduleSet, ScheduleSetAnswer,
};

impl ScheduleHandlers for Opus {
    fn delete(
        &self,
        call: Admitted<ScheduleDelete>,
    ) -> BoxFuture<'_, Result<ScheduleDeleteAnswer, Refusal>> {
        Box::pin(async move { self.schedules().delete(call).await })
    }

    fn inspect(
        &self,
        call: Admitted<ScheduleInspect>,
    ) -> BoxFuture<'_, Result<ScheduleInspectAnswer, Refusal>> {
        Box::pin(async move { self.schedules().inspect(call).await })
    }

    fn list(
        &self,
        call: Admitted<ScheduleList>,
    ) -> BoxFuture<'_, Result<ScheduleListAnswer, Refusal>> {
        Box::pin(async move { self.schedules().list(call).await })
    }

    fn pause(
        &self,
        call: Admitted<SchedulePause>,
    ) -> BoxFuture<'_, Result<SchedulePauseAnswer, Refusal>> {
        Box::pin(async move { self.schedules().pause(call).await })
    }

    fn resume(
        &self,
        call: Admitted<ScheduleResume>,
    ) -> BoxFuture<'_, Result<ScheduleResumeAnswer, Refusal>> {
        Box::pin(async move { self.schedules().resume(call).await })
    }

    fn set(
        &self,
        call: Admitted<ScheduleSet>,
    ) -> BoxFuture<'_, Result<ScheduleSetAnswer, Refusal>> {
        Box::pin(async move { self.schedules().set(call).await })
    }

    fn set_repeat(
        &self,
        call: Repeat<ScheduleSet>,
    ) -> BoxFuture<'_, Result<ScheduleSetAnswer, Refusal>> {
        Box::pin(async move { self.schedules().was_set(call).await })
    }
}
