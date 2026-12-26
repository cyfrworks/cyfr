// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use prima::Refusal;
use prima::task::BoxFuture;
use sanctum::Admitted;

use crate::Opus;
use crate::ops::{UsageHandlers, UsageRead, UsageReadAnswer};

impl UsageHandlers for Opus {
    fn read(&self, call: Admitted<UsageRead>) -> BoxFuture<'_, Result<UsageReadAnswer, Refusal>> {
        let _ = call;
        todo!()
    }
}
