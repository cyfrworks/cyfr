// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A canvas out of its rows, and what a batch leaves of it back into them.

use std::collections::{BTreeMap, BTreeSet};

use arca::{Charge, Head, HolderId, ScopedRead, ScopedTx, StagedBlob, StoreError, Value};
use prima::Refusal;
use prima::canvas::NodeId;

use crate::scene::batch::{Done, Kept};
use crate::scene::bounds::{MAX_ASSET_BYTES, MAX_ASSETS, MAX_NODES};
use crate::scene::doc::{Asset, Called, Doc, Node};
use crate::scene::undo;
use crate::tables::{
    ACTS_COME_BACK, ACTS_GO, ADD_ASSET, ADD_GONE, ADD_HISTORY, ADD_LOG, ADD_NODE, ADD_SCENE,
    ASSETS, AssetRow, DROP_ASSET, DROP_GONE, DROP_NODE, GONE_AFTER, GONE_OF, GoneRow, HISTORY,
    HISTORY_KEPT, HistoryRow, KeptRow, ModelColumn, NAMES, NEWEST_GONE, NODES, OLDEST_GONE,
    RevisionRow, SCENE, SET_ASSET_SOURCES, SET_NODE, SET_SCENE, SceneRow, TRIM_ACTS, TRIM_GONE,
    TRIM_HISTORY, TRIM_LOG, TextRow, flag, integer, json as written,
};

/// Rises with every change of any canvas: whoever follows one looks again.
pub(crate) const CHANGED: Head = Head::new("canvas.changed");

/// How many of the newest revisions a reader comes back from.
pub(crate) const REPLAYED: u64 = 500;
/// How many of them can be undone, and how much is kept to do so.
const UNDONE: usize = 1_000;
const HISTORY_BYTES: u64 = 16 * 1024 * 1024;
/// How many of the nodes that went are remembered at most, the newest: four
/// times what a canvas holds. What went longer ago an undo does not bring
/// back.
const REMEMBERED: usize = 4 * MAX_NODES;
/// How many of them one batch lets go of at the least, where there are more,
/// with all that went together with the last. A batch adds a few hundred nodes
/// at the most, and none goes that was not added, so whatever a canvas has
/// comes down to what is remembered, and each batch is done in time.
const LET_GO: usize = 1_000;
/// The most nodes that one item of the stream tells of.
const TOLD_AT_ONCE: usize = 500;

const CORRUPT: StoreError = StoreError::Corrupt {
    statement: "canvas_nodes",
};

/// How far the canvas of `thread` has come: 0 for one nobody drew on.
pub(crate) fn revision(rows: &impl ScopedRead, thread: &str) -> Result<u64, StoreError> {
    let scene: Option<SceneRow> = rows.one(SCENE, [("thread", Value::Text(thread))])?;
    Ok(scene.map_or(0, |it| it.0))
}

/// The whole canvas of `thread`, without what the files of its models call
/// things, and without what went.
pub(crate) fn load(rows: &impl ScopedRead, thread: &str) -> Result<Doc, StoreError> {
    let of = || [("thread", Value::Text(thread))];
    let revision = revision(rows, thread)?;
    if revision == 0 {
        return Ok(Doc::default());
    }
    let nodes: Vec<Node> = rows.many(NODES, of())?;
    let assets: Vec<AssetRow> = rows.many(ASSETS, of())?;
    let assets = assets.into_iter().map(|it| it.asset);
    Ok(Doc::new(revision, nodes, assets))
}

/// Reads when each of `nodes` went into `doc`, as far as that is kept.
pub(crate) fn load_gone(
    rows: &impl ScopedRead,
    thread: &str,
    doc: &mut Doc,
    nodes: impl IntoIterator<Item = NodeId>,
) -> Result<(), StoreError> {
    for id in nodes {
        let gone: Vec<GoneRow> = rows.many(GONE_OF, node_of(thread, &id))?;
        gone.into_iter().for_each(|it| it.tells(doc));
    }
    Ok(())
}

/// Reads what went after the revision `after` into `doc`, as far as that is
/// kept.
pub(crate) fn load_gone_after(
    rows: &impl ScopedRead,
    thread: &str,
    doc: &mut Doc,
    after: u64,
) -> Result<(), StoreError> {
    let of = [
        ("thread", Value::Text(thread)),
        ("after", integer(after)),
        ("limit", integer(REMEMBERED as u64)),
    ];
    let gone: Vec<GoneRow> = rows.many(GONE_AFTER, of)?;
    gone.into_iter().for_each(|it| it.tells(doc));
    Ok(())
}

/// Reads what the files of `assets` call things into `doc`, for those of them
/// that are models of it.
pub(crate) fn load_names(
    rows: &impl ScopedRead,
    thread: &str,
    doc: &mut Doc,
    assets: impl IntoIterator<Item = String>,
) -> Result<(), StoreError> {
    for id in assets {
        let of = [("thread", Value::Text(thread)), ("asset", Value::Text(&id))];
        if let Some(asset) = doc.assets.get_mut(&id)
            && let Some(TextRow(names)) = rows.one(NAMES, of)?
        {
            asset.called = Called::stored(names);
        }
    }
    Ok(())
}

/// Fails if anything that was read of `doc` was not what was stored there, or
/// if anything was asked of it that was not read.
pub(crate) fn sound(doc: &Doc) -> Result<(), StoreError> {
    if doc.is_corrupt() {
        Err(CORRUPT)
    } else {
        Ok(())
    }
}

/// What is kept of undoing the revision `undone`.
pub(crate) fn kept(rows: &impl ScopedRead, thread: &str, undone: u64) -> Result<Kept, StoreError> {
    let of = [
        ("thread", Value::Text(thread)),
        ("revision", integer(undone)),
    ];
    let Some(row) = rows.one::<_, HistoryRow>(HISTORY, of)? else {
        return Ok(Kept::Gone);
    };
    Ok(Kept::There {
        by: row.by,
        pieces: undo::read(&row.pieces).ok_or(StoreError::Corrupt {
            statement: "HISTORY",
        })?,
    })
}

fn put_node(
    rows: &impl ScopedTx,
    thread: &str,
    node: &Node,
    is_new: bool,
) -> Result<(), StoreError> {
    let (props, marks, folded) = node.bag.written().map_err(|_| StoreError::Internal)?;
    let (holds, assets) = (written(&node.holds)?, written(&node.assets)?);
    let (person, sources) = (node.by.person.to_string(), written(&node.sources)?);
    let used_by = node.used.map(|it| it.by.to_string());
    let placed = node.placed.as_ref();
    let edge = |of: fn(&crate::ops::canvas::Placed) -> i64| {
        placed.map_or(Value::Null, |it| Value::Integer(of(it)))
    };
    let row = [
        ("thread_id", Value::Text(thread)),
        ("node", Value::Text(node.id.as_str())),
        ("kind", Value::Text(crate::scene::kinds::word(node.kind))),
        (
            "inside",
            node.inside
                .as_ref()
                .map_or(Value::Null, |it| Value::Text(it.as_str())),
        ),
        ("place", Value::Integer(node.order)),
        ("props", Value::Text(&props)),
        ("marks", Value::Text(&marks)),
        ("folded", integer(folded)),
        ("holds", Value::Text(&holds)),
        ("assets", Value::Text(&assets)),
        ("x", edge(|it| it.x)),
        ("y", edge(|it| it.y)),
        ("w", edge(|it| it.w as i64)),
        ("h", edge(|it| it.h as i64)),
        ("made", integer(node.made)),
        ("changed", integer(node.changed)),
        ("person_id", Value::Text(&person)),
        ("by_hand", flag(node.by.is_hand())),
        ("people", integer(node.used.map_or(0, |it| it.people))),
        (
            "used_at",
            node.used.map_or(Value::Null, |it| integer(it.last)),
        ),
        (
            "used_by",
            used_by.as_deref().map_or(Value::Null, Value::Text),
        ),
        ("bytes", integer(node.weight.bytes)),
        ("copies", integer(node.weight.copies)),
        ("triangles", integer(node.weight.triangles)),
        ("memory", integer(node.weight.memory)),
        ("source_scopes", Value::Text(&sources)),
    ];
    rows.run(if is_new { ADD_NODE } else { SET_NODE }, row)
        .map(drop)
}

/// A file that a batch brings in: staged where the thread's bytes are, and
/// charged to whoever brings it.
pub(crate) struct Brought {
    pub(crate) asset: String,
    pub(crate) staged: StagedBlob,
    pub(crate) charge: Charge,
}

/// The two names every statement of one node has.
fn node_of<'a>(thread: &'a str, node: &'a NodeId) -> [(&'static str, Value<'a>); 2] {
    [
        ("thread", Value::Text(thread)),
        ("node", Value::Text(node.as_str())),
    ]
}

/// Writes what a batch leaves: its nodes, its files, what it touched, what
/// undoes it, and that the canvas has come one further. What is kept no
/// longer goes with it.
pub(crate) fn save(
    rows: &impl ScopedTx,
    thread: &str,
    done: &Done,
    brought: Vec<Brought>,
) -> Result<(), Refusal> {
    sound(&done.doc)?;
    for (id, was) in done.doc.before() {
        save_node(rows, thread, done, (id, was))?;
    }
    let scene = [
        ("thread_id", Value::Text(thread)),
        ("revision", integer(done.revision)),
    ];
    if done.revision == 1 {
        rows.run(ADD_SCENE, scene)?;
    } else {
        let [_, revision] = scene;
        rows.run(SET_SCENE, [("thread", Value::Text(thread)), revision])?;
    }
    save_log(rows, thread, done)?;
    let kept = save_history(rows, thread, done)?;
    save_assets(rows, thread, done, brought, &kept)?;
    rows.signal(CHANGED);
    Ok(())
}

fn save_node(
    rows: &impl ScopedTx,
    thread: &str,
    done: &Done,
    (id, was): (&NodeId, Option<&Node>),
) -> Result<(), StoreError> {
    let now = done.doc.get(id);
    let (person, revision) = (done.by.person.to_string(), done.revision);
    match now {
        Some(node) => put_node(rows, thread, node, was.is_none())?,
        None if was.is_some() => rows.run(DROP_NODE, node_of(thread, id)).map(drop)?,
        None => {}
    }
    // One of the same id that was removed and added is another, and what
    // people did with the one is not what they did with the other.
    if was.map(|it| it.made) == now.map(|it| it.made) {
        return Ok(());
    }
    let [of_thread, of_node] = node_of(thread, id);
    if let Some(was) = was {
        let went = done.again.get(id).copied();
        let gone = [
            ("thread_id", Value::Text(thread)),
            of_node,
            ("made", integer(was.made)),
            ("revision", integer(revision)),
            ("person_id", Value::Text(&person)),
            ("by_hand", flag(done.by.is_hand())),
            ("went", went.map_or(Value::Null, integer)),
        ];
        rows.run(ADD_GONE, gone)?;
    }
    if let Some(now) = now {
        rows.run(DROP_GONE, [of_thread, of_node, ("made", integer(now.made))])?;
    }
    if let Some(was) = was.filter(|it| it.used.is_some()) {
        let goes = [
            of_thread,
            of_node,
            ("made", integer(was.made)),
            ("gone_at", integer(revision)),
        ];
        rows.run(ACTS_GO, goes)?;
    }
    if let Some(now) = now.filter(|it| it.used.is_some()) {
        rows.run(
            ACTS_COME_BACK,
            [of_thread, of_node, ("made", integer(now.made))],
        )?;
    }
    Ok(())
}

fn save_log(rows: &impl ScopedTx, thread: &str, done: &Done) -> Result<(), StoreError> {
    let person = done.by.person.to_string();
    let touched = (done.touched.len() <= TOLD_AT_ONCE).then(|| written(&done.touched));
    let touched = touched.transpose()?;
    let log = [
        ("thread_id", Value::Text(thread)),
        ("revision", integer(done.revision)),
        ("person_id", Value::Text(&person)),
        ("by_hand", flag(done.by.is_hand())),
        ("nodes", touched.as_deref().map_or(Value::Null, Value::Text)),
        ("at", integer(rows.now().0)),
    ];
    rows.run(ADD_LOG, log)?;
    if let Some(through) = done.revision.checked_sub(REPLAYED).filter(|it| *it > 0) {
        let through = [
            ("thread", Value::Text(thread)),
            ("through", integer(through)),
        ];
        rows.run(TRIM_LOG, through)?;
    }
    trim_gone(rows, thread, done.revision)
}

/// Lets go of what went too long ago, or before as many others as are kept:
/// what undoes a removal goes by who removed it last, and is kept as long.
fn trim_gone(rows: &impl ScopedTx, thread: &str, revision: u64) -> Result<(), StoreError> {
    let nth = |statement, past: usize| -> Result<Option<u64>, StoreError> {
        let of = [
            ("thread", Value::Text(thread)),
            ("past", integer(past as u64)),
        ];
        let row: Option<RevisionRow> = rows.one(statement, of)?;
        Ok(row.map(|it| it.0))
    };
    let past = nth(NEWEST_GONE, REMEMBERED)?.unwrap_or(0);
    let past = past.max(revision.saturating_sub(UNDONE as u64));
    let through = nth(OLDEST_GONE, LET_GO)?.map_or(past, |it| it.min(past));
    let through = [
        ("thread", Value::Text(thread)),
        ("through", integer(through)),
    ];
    rows.run(TRIM_GONE, through).map(drop)
}

/// Keeps what undoes the batch, and lets go of what is past keeping: the
/// oldest of so many, of so many bytes, and of those that alone hold more
/// files than a canvas has. Answers every asset that what is kept could
/// bring back.
fn save_history(
    rows: &impl ScopedTx,
    thread: &str,
    done: &Done,
) -> Result<BTreeSet<String>, StoreError> {
    let person = done.by.person.to_string();
    let pieces = undo::written(&done.pieces).map_err(|_| StoreError::Internal)?;
    let mut assets = undo::assets(&done.pieces);
    assets.extend(done.brought.iter().cloned());
    let named = written(&assets)?;
    let row = [
        ("thread_id", Value::Text(thread)),
        ("revision", integer(done.revision)),
        ("person_id", Value::Text(&person)),
        ("by_hand", flag(done.by.is_hand())),
        ("pieces", Value::Text(&pieces)),
        ("assets", Value::Text(&named)),
        ("size", integer(pieces.len() as u64)),
    ];
    rows.run(ADD_HISTORY, row)?;
    let kept: Vec<KeptRow> = rows.many(HISTORY_KEPT, [("thread", Value::Text(thread))])?;
    let mut held: BTreeSet<&str> = done
        .doc
        .nodes()
        .flat_map(|node| node.assets.iter().map(String::as_str))
        .collect();
    let size = |held: &BTreeSet<&str>| -> u64 {
        let assets = held.iter().filter_map(|it| done.doc.assets.get(*it));
        assets.map(|it| it.size).sum()
    };
    let (mut bytes, mut stays) = (0, BTreeSet::new());
    let mut through = None;
    for (nth, row) in kept.iter().enumerate() {
        bytes += row.size;
        held.extend(row.assets.iter().map(String::as_str));
        let is_past = nth >= UNDONE
            || bytes > HISTORY_BYTES
            || held.len() > MAX_ASSETS
            || size(&held) > MAX_ASSET_BYTES;
        if is_past {
            through = Some(row.revision);
            break;
        }
        stays.extend(row.assets.iter().cloned());
    }
    if let Some(through) = through {
        let through = [
            ("thread", Value::Text(thread)),
            ("through", integer(through)),
        ];
        rows.run(TRIM_HISTORY, through)?;
        rows.run(TRIM_ACTS, through)?;
    }
    Ok(stays)
}

/// Keeps each file that was brought in, and lets go of every one that no node
/// names and nothing that is `kept` could bring back.
fn save_assets(
    rows: &impl ScopedTx,
    thread: &str,
    done: &Done,
    brought: Vec<Brought>,
    kept: &BTreeSet<String>,
) -> Result<(), Refusal> {
    let there: Vec<AssetRow> = if done.doc.assets.is_empty() {
        Vec::new()
    } else {
        rows.many(ASSETS, [("thread", Value::Text(thread))])?
    };
    let there: BTreeMap<&str, &AssetRow> =
        there.iter().map(|it| (it.asset.id.as_str(), it)).collect();
    let named: BTreeSet<&String> = done.doc.nodes().flat_map(|node| &node.assets).collect();
    let stays = |id: &String| named.contains(id) || kept.contains(id);
    for file in brought {
        let Some(asset) = done.doc.assets.get(&file.asset) else {
            continue;
        };
        if there.contains_key(asset.id.as_str()) {
            let sources = written(&asset.sources)?;
            let grown = [
                ("source_scopes", Value::Text(&sources)),
                ("thread", Value::Text(thread)),
                ("asset", Value::Text(&asset.id)),
            ];
            rows.run(SET_ASSET_SOURCES, grown)?;
        } else if stays(&asset.id) {
            add_asset(rows, thread, done, asset, file)?;
        }
    }
    for (id, row) in there {
        if stays(&row.asset.id) {
            continue;
        }
        rows.release_blob(HolderId(row.holder.clone()))?;
        let gone = [("thread", Value::Text(thread)), ("asset", Value::Text(id))];
        rows.run(DROP_ASSET, gone)?;
    }
    Ok(())
}

fn add_asset(
    rows: &impl ScopedTx,
    thread: &str,
    done: &Done,
    asset: &Asset,
    file: Brought,
) -> Result<(), Refusal> {
    let holder = format!("canvas:{thread}:{}:{}", done.revision, asset.id);
    let blob = rows.publish_blob(file.staged, HolderId(holder.clone()), file.charge)?;
    let (digest, person) = (blob.digest.to_string(), done.by.person.to_string());
    let media = serde_json::to_value(asset.media).map_err(|_| StoreError::Internal)?;
    let model = asset.model.as_ref().map(|facts| ModelColumn {
        facts: facts.clone(),
        parts: asset.parts.clone(),
    });
    let names = asset.model.as_ref().map(|_| written(asset.names()));
    let (model, names) = (
        model.map(|it| written(&it)).transpose()?,
        names.transpose()?,
    );
    let sources = written(&asset.sources)?;
    let edge = |of: Option<u64>| of.map_or(Value::Null, integer);
    let row = [
        ("thread_id", Value::Text(thread)),
        ("asset", Value::Text(&asset.id)),
        ("digest", Value::Text(&digest)),
        ("holder", Value::Text(&holder)),
        ("media", Value::Text(media.as_str().unwrap_or_default())),
        ("size", integer(asset.size)),
        ("texture_bytes", integer(asset.texture_bytes)),
        ("width", edge(asset.edges.map(|it| it.0))),
        ("height", edge(asset.edges.map(|it| it.1))),
        ("model", model.as_deref().map_or(Value::Null, Value::Text)),
        ("person_id", Value::Text(&person)),
        ("source_scopes", Value::Text(&sources)),
        ("at", integer(rows.now().0)),
        ("names", names.as_deref().map_or(Value::Null, Value::Text)),
    ];
    Ok(rows.run(ADD_ASSET, row).map(drop)?)
}
