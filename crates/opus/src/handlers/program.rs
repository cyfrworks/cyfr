// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use prima::task::BoxFuture;
use prima::{Refusal, Seq};
use sanctum::{Admitted, Event, Grant, Repeat, Source};

use crate::Opus;
use crate::ops::{
    ProgramCreate, ProgramCreateAnswer, ProgramDelete, ProgramDeleteAnswer, ProgramHandlers,
    ProgramList, ProgramListAnswer, ProgramOutput, ProgramSession, ProgramSessionAnswer,
    ProgramUpdate, ProgramUpdateAnswer, program,
};

impl ProgramHandlers for Opus {
    fn create(
        &self,
        call: Admitted<ProgramCreate>,
    ) -> BoxFuture<'_, Result<ProgramCreateAnswer, Refusal>> {
        let _ = call;
        todo!()
    }

    fn create_repeat(
        &self,
        call: Repeat<ProgramCreate>,
    ) -> BoxFuture<'_, Result<ProgramCreateAnswer, Refusal>> {
        let _ = call;
        todo!()
    }

    fn delete(
        &self,
        call: Admitted<ProgramDelete>,
    ) -> BoxFuture<'_, Result<ProgramDeleteAnswer, Refusal>> {
        let _ = call;
        todo!()
    }

    fn list(
        &self,
        call: Admitted<ProgramList>,
    ) -> BoxFuture<'_, Result<ProgramListAnswer, Refusal>> {
        let _ = call;
        todo!()
    }

    fn session(
        &self,
        call: Admitted<ProgramSession>,
    ) -> BoxFuture<'_, Result<ProgramSessionAnswer, Refusal>> {
        let _ = call;
        todo!()
    }

    fn update(
        &self,
        call: Admitted<ProgramUpdate>,
    ) -> BoxFuture<'_, Result<ProgramUpdateAnswer, Refusal>> {
        let _ = call;
        todo!()
    }

    fn update_repeat(
        &self,
        call: Repeat<ProgramUpdate>,
    ) -> BoxFuture<'_, Result<ProgramUpdateAnswer, Refusal>> {
        let _ = call;
        todo!()
    }

    fn output(
        &self,
        grant: Grant<ProgramOutput>,
        after: Option<Seq>,
    ) -> BoxFuture<'_, Result<Source<Event<program::Written>>, Refusal>> {
        let _ = (grant, after);
        todo!()
    }

    fn session_repeat(
        &self,
        call: Repeat<ProgramSession>,
    ) -> BoxFuture<'_, Result<ProgramSessionAnswer, Refusal>> {
        let _ = call;
        todo!()
    }
}
