// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What answers for the operations Compendium owns.

use prima::Refusal;
use prima::task::BoxFuture;
use sanctum::{Admitted, Repeat};

use crate::Compendium;
use crate::ops::{FrameHandlers, FrameOpen, FrameOpenAnswer};

impl FrameHandlers for Compendium {
    fn open(&self, call: Admitted<FrameOpen>) -> BoxFuture<'_, Result<FrameOpenAnswer, Refusal>> {
        todo!()
    }

    fn open_repeat(
        &self,
        call: Repeat<FrameOpen>,
    ) -> BoxFuture<'_, Result<FrameOpenAnswer, Refusal>> {
        todo!()
    }
}
