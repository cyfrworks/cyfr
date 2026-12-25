// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Aqua answers for others. Each holds nothing, and reads through the
//! transaction it is given.

use aqua_core::{CapturedMessage, CapturedTurn};
use arca::{AthanorGrant, AthanorRead, ReadTx, SeatCheck, WriteTx};
use opus::{PackMount, PackSource};
use prima::{Generation, MessageId, Refusal, TurnId};

/// The packs a person's program sessions see.
pub struct Packs;

impl PackSource for Packs {
    fn packs<'x>(
        &self,
        tx: &ReadTx<'x>,
        grant: &AthanorGrant<'x>,
    ) -> Result<Vec<PackMount>, Refusal> {
        todo!()
    }
}

/// Which step of each turn is open, by Aqua's own rows.
pub struct Fences;

impl Fences {
    /// Whether `turn` is one of `rows` and `fence` is the step it has open:
    /// not one that landed, was taken over, or never was.
    pub fn holds(
        &self,
        rows: &AthanorRead<'_, '_>,
        turn: TurnId,
        fence: Generation,
    ) -> Result<bool, Refusal> {
        todo!()
    }
}

/// What was said and done, for whoever remembers it. `cyfrd` hands it to
/// Memory, which names no part of this crate.
pub struct Capture;

impl Capture {
    /// A message of a person's own thread, or none when it is gone.
    pub fn message<'x>(
        tx: &WriteTx<'x>,
        grant: &AthanorGrant<'x>,
        id: MessageId,
    ) -> Result<Option<CapturedMessage>, Refusal> {
        todo!()
    }

    /// A message of a shared thread, or none when it is gone.
    pub fn shared_message<'x>(
        tx: &WriteTx<'x>,
        seat: &SeatCheck<'x>,
        id: MessageId,
    ) -> Result<Option<CapturedMessage>, Refusal> {
        todo!()
    }

    pub fn turn<'x>(
        tx: &WriteTx<'x>,
        grant: &AthanorGrant<'x>,
        id: TurnId,
    ) -> Result<Option<CapturedTurn>, Refusal> {
        todo!()
    }
}
