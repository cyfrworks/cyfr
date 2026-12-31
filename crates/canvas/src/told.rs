// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person did in a thread of their own, for their Aqua to be told: in
//! the words they had in front of them, whatever becomes of the control. It
//! waits for as long as the record that says so does, and is taken once.

use arca::{
    AthanorTx, OutboxRecord, RecordKind, ScopedRead as _, ScopedTx as _, StoreError, Value,
    WallTime,
};
use prima::canvas::NodeId;
use prima::{PersonId, Refusal, Revision, ScopeSet, ThreadId};
use serde::{Deserialize, Serialize};

use crate::scene::act::Said;
use crate::tables::{ADD_TOLD, DROP_TOLD, TOLD, TextRow, integer, json};

/// Owed when a person used a control of a thread of their own that tells. An
/// act on a canvas that others read owes nobody anything: nobody's Aqua is
/// woken by it.
pub const ACTED: RecordKind = RecordKind::new("canvas.acted");

/// What an `ACTED` record says.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Acted {
    pub thread: ThreadId,
    pub revision: Revision,
}

/// What a person did with a control, as they read it. It never crosses the
/// wire.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Told {
    pub at: u64,
    pub person: PersonId,
    pub node: NodeId,
    /// The control's kind, in the catalog's word.
    pub kind: String,
    /// What it is called.
    pub label: String,
    /// Who wrote what it shows, and whether by hand.
    pub drawn_by: PersonId,
    pub drawn_by_hand: bool,
    pub said: Said,
    /// Everything the control was written from.
    pub source_scopes: ScopeSet,
}

/// Which control it was, and never what was said with it.
impl std::fmt::Debug for Told {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "what {} did with a {}", self.person, self.kind)
    }
}

impl Told {
    pub fn at(&self) -> WallTime {
        WallTime(self.at)
    }
}

/// Keeps `told` and owes it, in the transaction of the act.
pub(crate) fn tell(
    rows: &AthanorTx<'_, '_>,
    thread: ThreadId,
    revision: Revision,
    told: &Told,
) -> Result<(), Refusal> {
    let (id, told) = (thread.to_string(), json(told)?);
    let row = [
        ("thread_id", Value::Text(&id)),
        ("revision", integer(revision.0)),
        ("told", Value::Text(&told)),
    ];
    rows.run(ADD_TOLD, row)?;
    let acted = Acted { thread, revision };
    rows.emit(OutboxRecord {
        kind: ACTED,
        source_id: id,
        source_revision: revision,
        payload: serde_json::to_value(acted).map_err(|_| StoreError::Internal)?,
    })?;
    Ok(())
}

pub(crate) fn take(
    rows: &AthanorTx<'_, '_>,
    thread: ThreadId,
    revision: Revision,
) -> Result<Option<Told>, Refusal> {
    let id = thread.to_string();
    let of = [
        ("thread", Value::Text(&id)),
        ("revision", integer(revision.0)),
    ];
    let Some(TextRow(told)) = rows.one(TOLD, of)? else {
        return Ok(None);
    };
    rows.run(DROP_TOLD, of)?;
    let told = serde_json::from_str(&told);
    let told = told.map_err(|_| StoreError::Corrupt { statement: "TOLD" })?;
    Ok(Some(told))
}
