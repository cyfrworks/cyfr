// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How one domain hears of another's commit: a record it must act on, or a
//! signal to look again.

use prima::{Refusal, Revision, ScopeId, Seq};

use crate::store::WallTime;

/// A kind of outbox record: `opus.run.ended`. Its owner declares it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct RecordKind(&'static str);

impl RecordKind {
    pub const fn new(name: &'static str) -> Self {
        Self(name)
    }

    pub const fn name(self) -> &'static str {
        self.0
    }
}

/// A durable reaction that is owed, committed with what caused it. It
/// carries ids and revisions, and never what a person wrote.
#[derive(Debug, Clone, PartialEq)]
pub struct OutboxRecord {
    pub kind: RecordKind,
    pub source_id: String,
    pub source_revision: Revision,
    pub payload: serde_json::Value,
}

/// A record as its consumer reads it.
#[derive(Debug, Clone, PartialEq)]
pub struct Delivered {
    pub seq: Seq,
    /// None for the home's own.
    pub scope: Option<ScopeId>,
    pub kind: String,
    pub source_id: String,
    pub source_revision: Revision,
    pub payload: serde_json::Value,
    pub at: WallTime,
}

impl Delivered {
    /// The payload as its owner's type for it.
    pub fn read<T: serde::de::DeserializeOwned>(&self) -> Result<T, Refusal> {
        serde_json::from_value(self.payload.clone()).map_err(|_| {
            crate::StoreError::Corrupt {
                statement: "outbox",
            }
            .into()
        })
    }
}

/// A consumer of records. `cyfrd` refuses to build with a kind nobody
/// consumes, or a consumer of a kind nobody emits.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ConsumerSpec {
    /// `opus.card`.
    pub name: &'static str,
    pub subscribes: &'static [RecordKind],
    /// The domain's own table of cursors.
    pub cursors: &'static str,
    /// Where a record goes that failed too often.
    pub parked: &'static str,
}

/// Something a reader watches: a counter that says only that there is more
/// to read. Losing one costs time and never a fact.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Head(&'static str);

impl Head {
    pub const fn new(name: &'static str) -> Self {
        Self(name)
    }

    /// The head of a kind of record, which rises with each one.
    pub const fn of(kind: RecordKind) -> Self {
        Self(kind.0)
    }

    pub const fn name(self) -> &'static str {
        self.0
    }
}
