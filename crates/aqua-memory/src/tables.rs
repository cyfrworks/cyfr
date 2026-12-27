// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The tables of this crate, which no other crate's statements reach.

use arca::{Record, Row, StoreError, Value, WallTime};
use prima::{Revision, ScopeSet};

use crate::learned::Kind;

/// Marks a statement as this crate's.
pub(crate) enum AquaMemoryTables {}

/// Where each of this crate's consumers keeps its place, and what it gave up
/// on.
pub(crate) const CURSORS: &str = "aqua_memory_outbox_cursors";
pub(crate) const GIVEN_UP: &str = "aqua_memory_parked";

arca::domain! {
    AquaMemoryTables, prefix = "aqua_memory_", after = ["sanctum_", "opus_"];
    migrations = "migrations/";
    tables {
        aqua_memory_items: Either,
        aqua_memory_vectors: Either,
        aqua_memory_forgotten: Either,
        aqua_memory_outbox_cursors: Home,
        aqua_memory_parked: Home,
    }
    search { aqua_memory_fts = fts5 over aqua_memory_items (text) }
}

arca::statements! { AquaMemoryTables;
    ADD_ITEM = insert aqua_memory_items (
        source_event, kind, place, text, captured, source_scopes, revision, at
    );
    ITEM = query "SELECT i.* FROM own_aqua_memory_items i WHERE i.source_event = :source_event";
    LAST_PLACE = query "SELECT i.place FROM own_aqua_memory_items i
        ORDER BY i.place DESC LIMIT 1";
    // What was learned from the same turn once more, at a later revision. It
    // is not found again before it is published again.
    LEARN_AGAIN = update aqua_memory_items
        set "text = '', captured = :captured, source_scopes = :source_scopes,
            revision = :revision, published_fence = NULL, at = :at"
        where "source_event = :source_event AND revision < :revision";
    UNPUBLISHED = query "SELECT i.* FROM own_aqua_memory_items i
        WHERE i.published_fence IS NULL ORDER BY i.place LIMIT 1";
    // Only what was read is published: one that was learned again since, or
    // forgotten, is not.
    PUBLISH = update aqua_memory_items
        set "text = :text, captured = NULL, published_fence = :published_fence"
        where "source_event = :source_event AND revision = :revision
            AND published_fence IS NULL";
    DROP_ITEM = delete aqua_memory_items where "source_event = :source_event";
    FORGET = insert aqua_memory_forgotten (source_event);
    FORGOTTEN = query "SELECT f.source_event FROM own_aqua_memory_forgotten f
        WHERE f.source_event = :source_event";

    // Every set of scopes that something here was written from.
    SOURCES = query "SELECT DISTINCT i.source_scopes FROM own_aqua_memory_items i";
    // Of these, what is written from a set among `:hidden` takes no place that
    // something else would have: it is left out before any limit.
    LISTED = query "SELECT i.* FROM own_aqua_memory_items i
        WHERE i.place < :place AND i.published_fence IS NOT NULL
            AND instr(:hidden, i.source_scopes) = 0
        ORDER BY i.place DESC LIMIT :limit";
    RECALL = search aqua_memory_fts for ":words" in "own_aqua_memory_items i"
        where "instr(:hidden, i.source_scopes) = 0" limit 50;
    VECTORS = query "SELECT v.source_event, v.vector FROM own_aqua_memory_vectors v
        CROSS JOIN own_aqua_memory_items i ON i.source_event = v.source_event
        WHERE v.embedder = :embedder AND instr(:hidden, i.source_scopes) = 0
        ORDER BY v.place DESC LIMIT 1000";

    ADD_VECTOR = insert aqua_memory_vectors (source_event, place, embedder, vector);
    DROP_VECTOR = delete aqua_memory_vectors where "source_event = :source_event";

    PASSED = query "SELECT c.seq FROM aqua_memory_outbox_cursors c
        WHERE c.consumer = :consumer";
}

/// A number as a column holds it. None of these comes near a column's end.
pub(crate) fn integer(number: u64) -> Value<'static> {
    Value::Integer(i64::try_from(number).unwrap_or(i64::MAX))
}

pub(crate) fn json(scopes: &ScopeSet) -> Result<String, StoreError> {
    serde_json::to_string(scopes).map_err(|_| StoreError::Internal)
}

const fn corrupt(statement: &'static str) -> StoreError {
    StoreError::Corrupt { statement }
}

fn number(row: &Row<'_>, column: &'static str) -> Result<u64, StoreError> {
    u64::try_from(row.integer(column)?).map_err(|_| corrupt(column))
}

fn scopes(row: &Row<'_>) -> Result<ScopeSet, StoreError> {
    serde_json::from_str(row.text("source_scopes")?).map_err(|_| corrupt("source_scopes"))
}

/// One thing that is remembered.
pub(crate) struct ItemRow {
    pub(crate) source: String,
    pub(crate) kind: Kind,
    pub(crate) place: u64,
    pub(crate) text: String,
    /// Until it is published.
    pub(crate) captured: Option<String>,
    pub(crate) source_scopes: ScopeSet,
    pub(crate) revision: Revision,
    pub(crate) at: WallTime,
}

impl Record for ItemRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let captured = match row.get("captured")? {
            Value::Null => None,
            Value::Text(captured) => Some(captured.to_owned()),
            Value::Integer(_) | Value::Blob(_) => return Err(corrupt("captured")),
        };
        Ok(Self {
            source: row.text("source_event")?.to_owned(),
            kind: Kind::from_name(row.text("kind")?).ok_or(corrupt("kind"))?,
            place: number(row, "place")?,
            text: row.text("text")?.to_owned(),
            captured,
            source_scopes: scopes(row)?,
            revision: Revision(number(row, "revision")?),
            at: WallTime(number(row, "at")?),
        })
    }
}

/// What one of them means.
pub(crate) struct VectorRow {
    pub(crate) source: String,
    pub(crate) vector: Vec<u8>,
}

impl Record for VectorRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let Value::Blob(vector) = row.get("vector")? else {
            return Err(corrupt("vector"));
        };
        Ok(Self {
            source: row.text("source_event")?.to_owned(),
            vector: vector.to_vec(),
        })
    }
}

/// One set of scopes, and the text a column has of it.
pub(crate) struct SourcesRow {
    pub(crate) text: String,
    pub(crate) scopes: ScopeSet,
}

impl Record for SourcesRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            text: row.text("source_scopes")?.to_owned(),
            scopes: scopes(row)?,
        })
    }
}

/// Something that was forgotten.
pub(crate) struct ForgottenRow;

impl Record for ForgottenRow {
    fn read(_row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self)
    }
}

/// The place of the last thing learned in a scope.
pub(crate) struct PlaceRow(pub(crate) u64);

impl Record for PlaceRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        number(row, "place").map(Self)
    }
}

/// The last record a consumer passed.
pub(crate) struct PassedRow(pub(crate) u64);

impl Record for PassedRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        number(row, "seq").map(Self)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::consumers::{Capture, Purge};
    use crate::publish::Publish;

    /// Each statement is run in a scope of its own beside another with the
    /// same rows, the search among them, and then the scope is purged.
    #[test]
    fn no_statement_reaches_past_its_own_scope() {
        arca::testkit::check::<AquaMemoryTables>();
    }

    #[test]
    fn every_consumer_keeps_its_place_in_these_tables() {
        arca::testkit::check_consumer::<Capture>();
        arca::testkit::check_consumer::<Publish>();
        arca::testkit::check_consumer::<Purge>();
    }
}
