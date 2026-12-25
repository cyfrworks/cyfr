// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What answers for the operations Opus owns.

use prima::Refusal;
use prima::task::BoxFuture;
use sanctum::{Admitted, Repeat};

use crate::Opus;
use crate::ops::{RunHandlers, RunStart, RunStartAnswer};

impl RunHandlers for Opus {
    fn start(&self, call: Admitted<RunStart>) -> BoxFuture<'_, Result<RunStartAnswer, Refusal>> {
        Box::pin(async move {
            let run = self.runs().start(call).await?;
            Ok(RunStartAnswer::Started { run })
        })
    }

    fn start_repeat(
        &self,
        call: Repeat<RunStart>,
    ) -> BoxFuture<'_, Result<RunStartAnswer, Refusal>> {
        Box::pin(async move {
            let run = self.runs().started(call).await?;
            Ok(RunStartAnswer::Started { run })
        })
    }
}
