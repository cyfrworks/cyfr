// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Memory reads of Aqua's messages and turns. Neither names the other,
//! and this forwards between them and holds nothing.

use aqua::ports::Capture;
use aqua_core::{CapturedMessage, CapturedTurn};
use aqua_memory::{CaptureScope, CaptureSource};
use arca::{AthanorGrant, WriteTx};
use prima::{MessageId, Refusal, TurnId};

pub(crate) struct CaptureBridge;

impl CaptureSource for CaptureBridge {
    fn message<'x>(
        &self,
        tx: &WriteTx<'x>,
        scope: CaptureScope<'_, 'x>,
        id: MessageId,
    ) -> Result<Option<CapturedMessage>, Refusal> {
        match scope {
            CaptureScope::Athanor(grant) => Capture::message(tx, grant, id),
            CaptureScope::Shared(seat) => Capture::shared_message(tx, seat, id),
        }
    }

    fn turn<'x>(
        &self,
        tx: &WriteTx<'x>,
        grant: &AthanorGrant<'x>,
        id: TurnId,
    ) -> Result<Option<CapturedTurn>, Refusal> {
        Capture::turn(tx, grant, id)
    }
}
