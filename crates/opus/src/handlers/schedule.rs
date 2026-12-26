// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use prima::Refusal;
use prima::task::BoxFuture;
use sanctum::{Admitted, Repeat};

use crate::Opus;
use crate::ops::{
    ScheduleDelete, ScheduleDeleteAnswer, ScheduleHandlers, ScheduleList, ScheduleListAnswer,
    ScheduleSet, ScheduleSetAnswer,
};

impl ScheduleHandlers for Opus {
    fn delete(
        &self,
        call: Admitted<ScheduleDelete>,
    ) -> BoxFuture<'_, Result<ScheduleDeleteAnswer, Refusal>> {
        let _ = call;
        todo!()
    }

    fn list(
        &self,
        call: Admitted<ScheduleList>,
    ) -> BoxFuture<'_, Result<ScheduleListAnswer, Refusal>> {
        let _ = call;
        todo!()
    }

    fn set(
        &self,
        call: Admitted<ScheduleSet>,
    ) -> BoxFuture<'_, Result<ScheduleSetAnswer, Refusal>> {
        let _ = call;
        todo!()
    }

    fn set_repeat(
        &self,
        call: Repeat<ScheduleSet>,
    ) -> BoxFuture<'_, Result<ScheduleSetAnswer, Refusal>> {
        let _ = call;
        todo!()
    }
}
