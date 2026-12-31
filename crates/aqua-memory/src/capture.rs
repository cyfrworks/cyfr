// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Where Memory reads what was said, without naming whoever keeps it.

use aqua_core::{CapturedMessage, CapturedTurn};
use arca::{AthanorGrant, SeatCheck, WriteTx};
use prima::{MessageId, Refusal, TurnId};

/// Whose rows a message is in, by a witness of the same transaction.
pub enum CaptureScope<'a, 'x> {
    Athanor(&'a AthanorGrant<'x>),
    Shared(&'a SeatCheck<'x>),
}

/// Reads committed messages and turns in the transaction that remembers
/// them. `cyfrd` implements it over Aqua's own readers.
pub trait CaptureSource: Send + Sync {
    /// The message, or none when it is gone.
    fn message<'x>(
        &self,
        tx: &WriteTx<'x>,
        scope: CaptureScope<'_, 'x>,
        id: MessageId,
    ) -> Result<Option<CapturedMessage>, Refusal>;

    fn turn<'x>(
        &self,
        tx: &WriteTx<'x>,
        grant: &AthanorGrant<'x>,
        id: TurnId,
    ) -> Result<Option<CapturedTurn>, Refusal>;
}
