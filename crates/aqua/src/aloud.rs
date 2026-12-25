// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person's Aqua says where others read.

use aqua_core::NewMessage;
use arca::SharedTx;
use prima::{Generation, MessageId, Refusal, TurnId};
use sanctum::Cleared;

/// The step of a turn that speaks.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OpenStep {
    pub(crate) turn: TurnId,
    pub(crate) fence: Generation,
    pub(crate) seq: u64,
}

pub struct Aloud;

impl Aloud {
    /// Says `line` in the thread it was cleared for. The clearance is this
    /// transaction's own, and of exactly these words.
    #[expect(
        unused_variables,
        reason = "a signature whose body is `todo!()` uses none of them"
    )]
    pub fn say<'x>(
        tx: &SharedTx<'_, 'x>,
        clear: Cleared<'x>,
        step: &OpenStep,
        line: NewMessage,
    ) -> Result<MessageId, Refusal> {
        todo!()
    }
}
