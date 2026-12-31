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
        aqua_memory_sources: Either,
        aqua_memory_items: Either,
        aqua_memory_vectors: Either,
        aqua_memory_forgotten: Either,
        aqua_memory_outbox_cursors: Home,
        aqua_memory_parked: Home,
    }
    sources {
        // What is remembered of it is worked out from this.
        aqua_memory_items (captured) from sources,
    }
    sourceless {
        aqua_memory_sources: "It is the sources, each set by a number.",
        aqua_memory_vectors: "It is of an item, which has them.",
        aqua_memory_forgotten: "Which items there are to be no more.",
    }
    search { aqua_memory_fts = fts5 over aqua_memory_items (text) }
}

arca::statements! { AquaMemoryTables;
    ADD_ITEM = insert aqua_memory_items (
        source_event, kind, place, text, captured, sources, revision, waits, at
    );
    ITEM = query "SELECT i.* FROM own_aqua_memory_items i WHERE i.source_event = :source_event";
    LAST_PLACE = query "SELECT i.place FROM own_aqua_memory_items i
        ORDER BY i.place DESC LIMIT 1";
    // What was learned from the same turn once more, at a later revision. It
    // is not found again before it is published again.
    LEARN_AGAIN = update aqua_memory_items
        set "text = '', captured = :captured, sources = :sources,
            revision = :revision, waits = :waits, published_fence = NULL, at = :at"
        where "source_event = :source_event AND revision < :revision";
    // The same revision of it, heard of once more.
    HEARD = update aqua_memory_items set "waits = :waits"
        where "source_event = :source_event AND revision = :revision";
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
    HEARD_LAST = delete aqua_memory_forgotten where "source_event = :source_event";

    ADD_SOURCES = insert aqua_memory_sources (number, source_scopes);
    SAME_SOURCES = query "SELECT s.number, s.source_scopes FROM own_aqua_memory_sources s
        WHERE s.source_scopes = :source_scopes";
    SOURCES = query "SELECT s.number, s.source_scopes FROM own_aqua_memory_sources s
        ORDER BY s.number";
    // Found by the key's end alone, however many sets there are. One that is
    // free between them stays so.
    NEXT_NUMBER = query "SELECT coalesce(max(s.number), 0) + 1 AS place
        FROM own_aqua_memory_sources s";
    // A set that nothing is written from any more.
    DROP_SOURCES = delete aqua_memory_sources where "number = :number AND NOT EXISTS (
        SELECT 1 FROM own_aqua_memory_items i WHERE i.sources = :number
    )";
    // `:ids` are the numbers of the sets that are shown where `:want` is 1, and
    // of those that are not where it is 0, each between commas. What is not
    // shown is left out before any limit, and takes no place that something
    // else would have.
    LISTED = query "SELECT i.* FROM own_aqua_memory_items i
        WHERE i.place < :place AND i.published_fence IS NOT NULL
            AND (instr(:ids, ',' || i.sources || ',') > 0) = :want
        ORDER BY i.place DESC LIMIT :limit";
    RECALL = search aqua_memory_fts for ":words" in "own_aqua_memory_items i"
        where "(instr(:ids, ',' || i.sources || ',') > 0) = :want" limit 50;
    VECTORS = query "SELECT v.source_event, v.vector FROM own_aqua_memory_vectors v
        CROSS JOIN own_aqua_memory_items i ON i.source_event = v.source_event
        WHERE v.embedder = :embedder AND (instr(:ids, ',' || i.sources || ',') > 0) = :want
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
    /// The number of the set it was written from.
    pub(crate) sources: u64,
    pub(crate) revision: Revision,
    /// Whether what it was learned from is still to be heard of again.
    pub(crate) waits: bool,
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
            sources: number(row, "sources")?,
            revision: Revision(number(row, "revision")?),
            waits: row.integer("waits")? == 1,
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

/// A set of scopes that something was written from.
pub(crate) struct SourcesRow {
    pub(crate) number: u64,
    pub(crate) scopes: ScopeSet,
}

impl Record for SourcesRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            number: number(row, "number")?,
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

/// A place in a scope: of the last thing learned there, or the number of the
/// next set.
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
