// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use prima::json::Document;
use prima::op::Projected;
use prima::task::BoxFuture;
use prima::{Refusal, Seq};
use sanctum::{Event, Grant, Source};

use crate::Opus;
use crate::ops::{
    RunsChanges, RunsHandlers, ScheduleRunsChanges, ScheduleRunsHandlers, SchedulesChanges,
    SchedulesHandlers,
};

type Opened<'a> = BoxFuture<'a, Result<Source<Event<Projected<Document>>>, Refusal>>;

impl RunsHandlers for Opus {
    fn changes(&self, grant: Grant<RunsChanges>, after: Option<Seq>) -> Opened<'_> {
        Box::pin(self.run_changes(grant, after))
    }
}

impl SchedulesHandlers for Opus {
    fn changes(&self, grant: Grant<SchedulesChanges>, after: Option<Seq>) -> Opened<'_> {
        Box::pin(self.schedule_changes(grant, after))
    }
}

impl ScheduleRunsHandlers for Opus {
    fn changes(&self, grant: Grant<ScheduleRunsChanges>, after: Option<Seq>) -> Opened<'_> {
        Box::pin(self.occurrence_changes(grant, after))
    }
}
