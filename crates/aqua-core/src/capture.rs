// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Memory is given of a message or a turn once it is committed.

use prima::{MessageId, Revision, ScopeSet, TurnId};
use serde::{Deserialize, Serialize};

/// Who wrote a message.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MessageKind {
    Person,
    Aqua,
    /// The home, to a person's Aqua: what a schedule or a webhook says when
    /// it fires, and what was done with a tile.
    Home,
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CapturedMessage {
    pub id: MessageId,
    pub revision: Revision,
    pub kind: MessageKind,
    pub text: String,
    /// Everything it was written from.
    pub source_scopes: ScopeSet,
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CapturedTurn {
    pub id: TurnId,
    pub revision: Revision,
    /// What it did, in a sentence or two.
    pub text: String,
    /// Everything it drew on.
    pub source_scopes: ScopeSet,
    /// Whether it waits for its person, and so may go on and end again. One
    /// that does not has ended for good.
    pub waits: bool,
}

prima::lengths_only! {
    CapturedMessage { text }
    CapturedTurn { text }
}
