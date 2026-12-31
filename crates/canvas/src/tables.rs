// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The tables of this crate, which no other crate's statements reach.

use std::collections::BTreeSet;
use std::str::FromStr;

use arca::{Record, Row, StoreError, Value};
use prima::canvas::NodeId;
use prima::digest::Digest;
use prima::{PersonId, ScopeSet};
use serde::Serialize;
use serde::de::DeserializeOwned;

use crate::ops::canvas::{Did, Media, ModelFacts, Placed};
use crate::scene::doc::{Asset, Bag, By, Called, Doc, Gone, Node, Places, Used, Weight};
use crate::scene::kinds;

/// Marks a statement as this crate's.
pub(crate) enum CanvasTables {}

/// Where this crate's consumer keeps its place, and what it gave up on.
pub(crate) const CURSORS: &str = "canvas_outbox_cursors";
pub(crate) const GIVEN_UP: &str = "canvas_parked";

arca::domain! {
    CanvasTables, prefix = "canvas_", after = ["sanctum_"];
    migrations = "migrations/";
    tables {
        canvas_scenes: Either,
        canvas_nodes: Either,
        canvas_gone: Either,
        canvas_log: Either,
        canvas_history: Either,
        canvas_assets: Either,
        canvas_acts: Either,
        canvas_answers: Athanor,
        canvas_told: Athanor,
        canvas_outbox_cursors: Home,
        canvas_parked: Home,
    }
    blobs { canvas_assets.digest held_by holder }
    sources {
        canvas_nodes (node, props) from source_scopes,
        canvas_assets (asset, names) from source_scopes,
        canvas_acts (did) from source_scopes,
    }
    sourceless {
        canvas_scenes: "A canvas's revision.",
        canvas_gone: "Which nodes went, told to whoever names one.",
        canvas_log: "Which nodes changed, each of which has its own.",
        canvas_history: "What was there before, each node of it with its own.",
        canvas_answers: "The Gate keeps what an answer was read from.",
        canvas_told: "What is told says its own.",
    }
}

arca::statements! { CanvasTables;
    SCENE = query "SELECT s.revision FROM own_canvas_scenes s WHERE s.thread_id = :thread";
    ADD_SCENE = insert canvas_scenes (thread_id, revision);
    SET_SCENE = update canvas_scenes set "revision = :revision" where "thread_id = :thread";

    NODES = query "SELECT n.* FROM own_canvas_nodes n WHERE n.thread_id = :thread";
    HAS_NODE = query "SELECT n.kind FROM own_canvas_nodes n
        WHERE n.thread_id = :thread AND n.node = :node";
    ADD_NODE = insert canvas_nodes (
        thread_id, node, kind, inside, place, props, marks, folded, holds, assets, x, y, w, h, made,
        changed, person_id, by_hand, people, used_at, used_by, bytes, copies, triangles, memory,
        source_scopes
    );
    SET_NODE = update canvas_nodes
        set "kind = :kind, inside = :inside, place = :place, props = :props, marks = :marks,
            folded = :folded,
            holds = :holds, assets = :assets, x = :x, y = :y, w = :w, h = :h, made = :made,
            changed = :changed, person_id = :person_id, by_hand = :by_hand, people = :people,
            used_at = :used_at, used_by = :used_by, bytes = :bytes, copies = :copies,
            triangles = :triangles, memory = :memory, source_scopes = :source_scopes"
        where "thread_id = :thread_id AND node = :node";
    DROP_NODE = delete canvas_nodes where "thread_id = :thread AND node = :node";

    GONE_OF = query "SELECT g.* FROM own_canvas_gone g
        WHERE g.thread_id = :thread AND g.node = :node";
    GONE_AFTER = query "SELECT g.* FROM own_canvas_gone g
        WHERE g.thread_id = :thread AND g.revision > :after ORDER BY g.revision DESC LIMIT :limit";
    NEWEST_GONE = query "SELECT g.revision FROM own_canvas_gone g
        WHERE g.thread_id = :thread ORDER BY g.revision DESC LIMIT 1 OFFSET :past";
    OLDEST_GONE = query "SELECT g.revision FROM own_canvas_gone g
        WHERE g.thread_id = :thread ORDER BY g.revision LIMIT 1 OFFSET :past";
    ADD_GONE = insert canvas_gone (thread_id, node, made, revision, person_id, by_hand, went);
    DROP_GONE = delete canvas_gone where "thread_id = :thread AND node = :node AND made = :made";
    TRIM_GONE = delete canvas_gone where "thread_id = :thread AND revision <= :through";

    ADD_LOG = insert canvas_log (thread_id, revision, person_id, by_hand, nodes, at);
    LOG_AFTER = query "SELECT l.* FROM own_canvas_log l
        WHERE l.thread_id = :thread AND l.revision > :after ORDER BY l.revision LIMIT :limit";
    TRIM_LOG = delete canvas_log where "thread_id = :thread AND revision <= :through";

    ADD_HISTORY = insert canvas_history (
        thread_id, revision, person_id, by_hand, pieces, assets, size
    );
    HISTORY = query "SELECT h.* FROM own_canvas_history h
        WHERE h.thread_id = :thread AND h.revision = :revision";
    HISTORY_KEPT = query "SELECT h.revision, h.size, h.assets FROM own_canvas_history h
        WHERE h.thread_id = :thread ORDER BY h.revision DESC";
    TRIM_HISTORY = delete canvas_history where "thread_id = :thread AND revision <= :through";

    ASSETS = query "SELECT a.asset, a.digest, a.holder, a.media, a.size, a.texture_bytes, a.width,
            a.height, a.model, a.source_scopes
        FROM own_canvas_assets a WHERE a.thread_id = :thread";
    NAMES = query "SELECT a.names AS text FROM own_canvas_assets a
        WHERE a.thread_id = :thread AND a.asset = :asset AND a.names IS NOT NULL";
    ASSET_OF = query "SELECT a.asset, a.digest, a.holder, a.media, a.size, a.texture_bytes, a.width,
            a.height, a.model, a.source_scopes
        FROM own_canvas_assets a
        WHERE a.thread_id = :thread AND a.digest = :digest ORDER BY a.asset LIMIT 1";
    ADD_ASSET = insert canvas_assets (
        thread_id, asset, digest, holder, media, size, texture_bytes, width, height, model,
        person_id, source_scopes, at, names
    );
    SET_ASSET_SOURCES = update canvas_assets set "source_scopes = :source_scopes"
        where "thread_id = :thread AND asset = :asset";
    DROP_ASSET = delete canvas_assets where "thread_id = :thread AND asset = :asset";

    ADD_ACT = insert canvas_acts (
        thread_id, node, made, person_id, revision, did, source_scopes, at
    );
    SET_ACT = update canvas_acts
        set "revision = :revision, did = :did, source_scopes = :source_scopes, at = :at"
        where "thread_id = :thread_id AND node = :node AND made = :made
            AND person_id = :person_id";
    ACTS_AFTER = query "SELECT a.* FROM own_canvas_acts a
        WHERE a.thread_id = :thread AND a.node = :node AND a.made = :made
            AND a.person_id > :after ORDER BY a.person_id LIMIT :limit";
    HAS_ACTED = query "SELECT a.revision FROM own_canvas_acts a
        WHERE a.thread_id = :thread AND a.node = :node AND a.made = :made
            AND a.person_id = :person";
    OLDEST_ACT = query "SELECT a.* FROM own_canvas_acts a
        WHERE a.thread_id = :thread AND a.node = :node AND a.made = :made
        ORDER BY a.revision LIMIT 1";
    DROP_ACT = delete canvas_acts where "thread_id = :thread AND node = :node AND made = :made
        AND person_id = :person";
    ACTS_GO = update canvas_acts set "gone_at = :gone_at"
        where "thread_id = :thread AND node = :node AND made = :made";
    ACTS_COME_BACK = update canvas_acts set "gone_at = NULL"
        where "thread_id = :thread AND node = :node AND made = :made";
    TRIM_ACTS = delete canvas_acts where "thread_id = :thread AND gone_at <= :through";

    ADD_ANSWER = insert canvas_answers (idem, thread_id, answer, at);
    ANSWER = query "SELECT a.answer AS text FROM own_canvas_answers a
        WHERE a.idem = :idem AND a.thread_id = :thread AND a.at > :since";
    DROP_ANSWER = delete canvas_answers where "idem = :idem";
    TRIM_ANSWERS = delete canvas_answers where "at <= :through";

    ADD_TOLD = insert canvas_told (thread_id, revision, told);
    TOLD = query "SELECT t.told AS text FROM own_canvas_told t
        WHERE t.thread_id = :thread AND t.revision = :revision";
    DROP_TOLD = delete canvas_told where "thread_id = :thread AND revision = :revision";
}

const fn corrupt(statement: &'static str) -> StoreError {
    StoreError::Corrupt { statement }
}

/// A number as a column holds it: none of these comes near a column's end.
pub(crate) fn integer(number: u64) -> Value<'static> {
    Value::Integer(i64::try_from(number).unwrap_or(i64::MAX))
}

pub(crate) fn flag(is_so: bool) -> Value<'static> {
    Value::Integer(i64::from(is_so))
}

pub(crate) fn json<T: Serialize + ?Sized>(value: &T) -> Result<String, StoreError> {
    serde_json::to_string(value).map_err(|_| StoreError::Internal)
}

fn number(row: &Row<'_>, column: &'static str) -> Result<u64, StoreError> {
    u64::try_from(row.integer(column)?).map_err(|_| corrupt(column))
}

fn parsed<T: FromStr>(row: &Row<'_>, column: &'static str) -> Result<T, StoreError> {
    row.text(column)?.parse().map_err(|_| corrupt(column))
}

fn read_json<T: DeserializeOwned>(row: &Row<'_>, column: &'static str) -> Result<T, StoreError> {
    serde_json::from_str(row.text(column)?).map_err(|_| corrupt(column))
}

/// A column that may hold nothing.
fn unless_null<T>(
    row: &Row<'_>,
    column: &'static str,
    read: impl FnOnce() -> Result<T, StoreError>,
) -> Result<Option<T>, StoreError> {
    match row.get(column)? {
        Value::Null => Ok(None),
        Value::Integer(_) | Value::Text(_) | Value::Blob(_) => read().map(Some),
    }
}

fn node_id(row: &Row<'_>, column: &'static str) -> Result<NodeId, StoreError> {
    NodeId::parse(row.text(column)?).map_err(|_| corrupt(column))
}

fn by(row: &Row<'_>) -> Result<By, StoreError> {
    let person: PersonId = parsed(row, "person_id")?;
    Ok(if row.integer("by_hand")? == 1 {
        By::hand(person)
    } else {
        By::aqua(person)
    })
}

pub(crate) struct SceneRow(pub(crate) u64);

impl Record for SceneRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        number(row, "revision").map(Self)
    }
}

/// That something is there.
pub(crate) struct There;

impl Record for There {
    fn read(_row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self)
    }
}

impl Record for Node {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let placed = unless_null(row, "x", || {
            Ok(Placed {
                x: row.integer("x")?,
                y: row.integer("y")?,
                w: number(row, "w")?,
                h: number(row, "h")?,
            })
        });
        let used = unless_null(row, "used_at", || {
            Ok(Used {
                people: number(row, "people")?,
                last: number(row, "used_at")?,
                by: parsed(row, "used_by")?,
            })
        });
        let props = row.text("props")?.to_owned();
        Ok(Self {
            id: node_id(row, "node")?,
            kind: kinds::of_word(row.text("kind")?).ok_or(corrupt("kind"))?,
            inside: unless_null(row, "inside", || node_id(row, "inside"))?,
            order: row.integer("place")?,
            bag: Bag::stored(props, row.text("marks")?.to_owned(), number(row, "folded")?),
            holds: read_json::<BTreeSet<NodeId>>(row, "holds")?,
            assets: read_json(row, "assets")?,
            placed: placed?,
            made: number(row, "made")?,
            changed: number(row, "changed")?,
            by: by(row)?,
            used: used?,
            weight: Weight {
                bytes: number(row, "bytes")?,
                copies: number(row, "copies")?,
                triangles: number(row, "triangles")?,
                memory: number(row, "memory")?,
            },
            sources: read_json(row, "source_scopes")?,
        })
    }
}

/// A node that is not there, when it was made, when it went, and which revision
/// it went by.
pub(crate) struct GoneRow(pub(crate) (NodeId, u64), pub(crate) Gone, pub(crate) u64);

impl Record for GoneRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let gone = Gone {
            at: number(row, "revision")?,
            by: by(row)?,
        };
        let went = unless_null(row, "went", || number(row, "went"))?;
        let node = (node_id(row, "node")?, number(row, "made")?);
        Ok(Self(node, gone, went.unwrap_or(gone.at)))
    }
}

impl GoneRow {
    /// Has `doc` know of it.
    pub(crate) fn tells(self, doc: &mut Doc) {
        let Self((id, made), gone, went) = self;
        let is_last = doc.gone.get(&id).is_none_or(|it| it.at < gone.at);
        if is_last && !doc.has(&id) {
            doc.gone.insert(id.clone(), gone);
        }
        doc.went.insert((id, made), went);
    }
}

pub(crate) struct RevisionRow(pub(crate) u64);

impl Record for RevisionRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        number(row, "revision").map(Self)
    }
}

pub(crate) struct LogRow {
    pub(crate) revision: u64,
    pub(crate) by: By,
    /// None where there were more than one item tells of.
    pub(crate) nodes: Option<Vec<NodeId>>,
    pub(crate) at: u64,
}

impl Record for LogRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            revision: number(row, "revision")?,
            by: by(row)?,
            nodes: unless_null(row, "nodes", || read_json(row, "nodes"))?,
            at: number(row, "at")?,
        })
    }
}

pub(crate) struct HistoryRow {
    pub(crate) by: By,
    pub(crate) pieces: String,
}

impl Record for HistoryRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            by: by(row)?,
            pieces: row.text("pieces")?.to_owned(),
        })
    }
}

/// What a kept undo takes, without what it is.
pub(crate) struct KeptRow {
    pub(crate) revision: u64,
    pub(crate) size: u64,
    pub(crate) assets: BTreeSet<String>,
}

impl Record for KeptRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            revision: number(row, "revision")?,
            size: number(row, "size")?,
            assets: read_json(row, "assets")?,
        })
    }
}

/// What a model's file says of itself, as one column holds it. What it calls
/// things is in another, which is read by itself.
#[derive(serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct ModelColumn {
    pub(crate) facts: ModelFacts,
    pub(crate) parts: Places,
}

pub(crate) struct AssetRow {
    pub(crate) asset: Asset,
    /// The text of its blob's `HolderId`.
    pub(crate) holder: String,
}

impl Record for AssetRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let media = serde_json::Value::from(row.text("media")?);
        let edges = unless_null(row, "width", || {
            Ok((number(row, "width")?, number(row, "height")?))
        });
        let model: Option<ModelColumn> = unless_null(row, "model", || read_json(row, "model"))?;
        let (facts, parts) = model.map_or_else(Default::default, |it| (Some(it.facts), it.parts));
        let asset = Asset {
            id: row.text("asset")?.to_owned(),
            blob: Digest::parse(row.text("digest")?).map_err(|_| corrupt("digest"))?,
            media: serde_json::from_value::<Media>(media).map_err(|_| corrupt("media"))?,
            size: number(row, "size")?,
            texture_bytes: number(row, "texture_bytes")?,
            edges: edges?,
            model: facts,
            parts,
            called: Called::default(),
            sources: read_json(row, "source_scopes")?,
        };
        Ok(Self {
            asset,
            holder: row.text("holder")?.to_owned(),
        })
    }
}

#[derive(Clone)]
pub(crate) struct ActRow {
    pub(crate) person: PersonId,
    pub(crate) revision: u64,
    pub(crate) did: Did,
    pub(crate) at: u64,
    pub(crate) sources: ScopeSet,
}

impl Record for ActRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            person: parsed(row, "person_id")?,
            revision: number(row, "revision")?,
            did: read_json(row, "did")?,
            at: number(row, "at")?,
            sources: read_json(row, "source_scopes")?,
        })
    }
}

/// One text and nothing else: a kept answer, or what is still to be told.
pub(crate) struct TextRow(pub(crate) String);

impl Record for TextRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        row.text("text").map(|text| Self(text.to_owned()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_statement_is_of_these_tables() {
        arca::testkit::check::<CanvasTables>();
    }
}
