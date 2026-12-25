// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Memory for its own and `cyfrd`'s tests: messages and turns a test lists.

use std::collections::BTreeMap;

use aqua_core::{CapturedMessage, CapturedTurn};
use arca::{AthanorGrant, WriteTx};
use prima::{MessageId, Refusal, ScopeId, TurnId};

use crate::{CaptureScope, CaptureSource};

/// Committed messages and turns by the scope they are in. One read from
/// another scope is not there.
#[derive(Default)]
pub struct FakeCaptureSource {
    messages: BTreeMap<(ScopeId, MessageId), CapturedMessage>,
    turns: BTreeMap<(ScopeId, TurnId), CapturedTurn>,
}

impl FakeCaptureSource {
    pub fn message(mut self, scope: ScopeId, message: CapturedMessage) -> Self {
        self.messages.insert((scope, message.id), message);
        self
    }

    pub fn turn(mut self, scope: ScopeId, turn: CapturedTurn) -> Self {
        self.turns.insert((scope, turn.id), turn);
        self
    }
}

impl CaptureSource for FakeCaptureSource {
    fn message<'x>(
        &self,
        _tx: &WriteTx<'x>,
        scope: CaptureScope<'_, 'x>,
        id: MessageId,
    ) -> Result<Option<CapturedMessage>, Refusal> {
        let scope = match scope {
            CaptureScope::Athanor(grant) => ScopeId::Athanor(grant.athanor()),
            CaptureScope::Shared(seat) => ScopeId::Shared(seat.thread()),
        };
        Ok(self.messages.get(&(scope, id)).cloned())
    }

    fn turn<'x>(
        &self,
        _tx: &WriteTx<'x>,
        grant: &AthanorGrant<'x>,
        id: TurnId,
    ) -> Result<Option<CapturedTurn>, Refusal> {
        Ok(self
            .turns
            .get(&(ScopeId::Athanor(grant.athanor()), id))
            .cloned())
    }
}
