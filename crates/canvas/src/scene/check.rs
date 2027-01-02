// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What of a batch can be told from the batch alone, before anything is read:
//! its names, its texts, its colours, its size, that it says each thing once,
//! and that what it says of one node goes together. Whatever is refused here
//! is refused whoever drew what before, and says nothing of it.

use std::collections::BTreeSet;

use prima::Refusal;
use prima::canvas::{Key, NodeId};
use prima::digest::Digest;
use serde_json::Value as Json;

use crate::ops::CanvasApplyArgs;
use crate::ops::canvas::{Bring, Kind, Op, Spot, TableRowsItem, VoxelsFillsItem};
use crate::scene::bounds::{Known, MAX_ASSETS, MAX_FILL_ROWS};
use crate::scene::kinds::{self, KINDS, is_keyed, key_of};
use crate::scene::needs;
use crate::scene::refusals::{self as no, at};
use crate::scene::voxels;

/// The most bytes one batch is, as JSON.
pub(crate) const MAX_BATCH: usize = 128 * 1024;

/// The colours that go by a name, and stay legible in light and dark.
const THEME: [&str; 15] = [
    "accent", "blue", "gray", "green", "ground", "ink", "line", "orange", "pink", "purple",
    "quiet", "raised", "red", "teal", "yellow",
];

/// A batch that passed every rule that needs no row. Nothing else reaches a
/// transaction.
#[derive(Debug, Clone)]
pub struct Checked {
    base: u64,
    ops: Vec<Op>,
    known: Known,
}

impl Checked {
    /// The revision its writer had read.
    pub(crate) fn base(&self) -> u64 {
        self.base
    }

    pub(crate) fn ops(&self) -> &[Op] {
        &self.ops
    }

    /// What its blocks leave standing.
    pub(crate) fn known(&self) -> &Known {
        &self.known
    }

    /// Each file it brings in, in its order.
    pub(crate) fn brings(&self) -> impl Iterator<Item = &Bring> {
        self.ops.iter().filter_map(|op| match op {
            Op::Bring(bring) => Some(bring),
            _ => None,
        })
    }
}

/// The same before anybody worked out what its blocks leave standing, which
/// keeps a processor for longer than whoever waits for a thread should.
#[derive(Debug)]
pub(crate) struct Stated {
    base: u64,
    ops: Vec<Op>,
}

impl Stated {
    /// Whether there is anything to work out.
    pub(crate) fn has_fills(&self) -> bool {
        self.ops.iter().any(|op| fills(op).is_some())
    }

    pub(crate) fn works_out(self) -> Checked {
        let known = self.ops.iter().filter_map(fills).filter_map(|fills| {
            let written = serde_json::to_value(fills).ok()?.to_string();
            Some((written, voxels::standing(fills)))
        });
        Checked {
            base: self.base,
            known: known.collect(),
            ops: self.ops,
        }
    }
}

pub(crate) fn check(args: &CanvasApplyArgs) -> Result<Stated, Refusal> {
    let written = serde_json::to_string(&args.ops).map_err(|_| no::BATCH_TOO_LONG)?;
    if written.len() > MAX_BATCH {
        return Err(no::BATCH_TOO_LONG);
    }
    // Each is a file to be read, looked into and copied, so more than a canvas
    // holds are none.
    let brings = args.ops.iter().filter(|op| matches!(op, Op::Bring(_)));
    if brings.count() > MAX_ASSETS {
        return Err(no::ASSETS);
    }
    let mut added = BTreeSet::new();
    for (nth, op) in args.ops.iter().enumerate() {
        if matches!(op, Op::Undo(_)) && args.ops.len() > 1 {
            return Err(no::UNDO_ALONE);
        }
        one(op, &mut added).map_err(|why| at(nth, why))?;
    }
    let rows = args.ops.iter().filter_map(fills).map(voxels::rows);
    if rows.sum::<u64>() > MAX_FILL_ROWS {
        return Err(no::FILLS);
    }
    Ok(Stated {
        base: args.base,
        ops: args.ops.clone(),
    })
}

/// The fills an operation gives.
fn fills(op: &Op) -> Option<&[VoxelsFillsItem]> {
    let kind = match op {
        Op::Add(add) => &add.is,
        Op::Set(set) => set.to.as_ref()?,
        Op::Place(_) | Op::Remove(_) | Op::Bring(_) | Op::Undo(_) => return None,
    };
    let Kind::Voxels(voxels) = kind else {
        return None;
    };
    voxels.fills.as_deref()
}

fn one<'a>(op: &'a Op, added: &mut BTreeSet<&'a str>) -> Result<(), Refusal> {
    let written = serde_json::to_value(op).map_err(|_| no::INCONSISTENT)?;
    reads(None, &written)?;
    match op {
        Op::Add(add) => {
            if !added.insert(&add.node) {
                return Err(no::ADDED_TWICE);
            }
            let has_rect = add.rect.is_some() || add.align_to.is_some();
            says_of_one(&add.node, Some(&add.is), has_rect)?;
            has_cells(Some(&add.is), |row| row.cells.is_some())?;
            is_beside(&add.node, add.align_to.as_ref().map(|it| &it.node))?;
            is_put(&add.node, add.at.as_ref())?;
            let kind = kinds::untyped(&add.is).map(|(kind, _)| kind);
            let is_on_board = add.at.as_ref().is_none_or(|it| it.inside.is_none());
            if is_on_board && !kind.is_none_or(kinds::is_of_boards) {
                return Err(no::NOT_HELD);
            }
        }
        Op::Set(set) => {
            let has_rect = set.rect.is_some() || set.align_to.is_some();
            says_of_one(&set.node, set.to.as_ref(), has_rect)?;
            // A change may say of a row that is there what it is about, alone.
            let says = |row: &TableRowsItem| row.cells.is_some() || row.about.is_some();
            has_cells(set.to.as_ref(), says)?;
            is_beside(&set.node, set.align_to.as_ref().map(|it| &it.node))?;
            let kind = set.to.as_ref().and_then(kinds::untyped);
            let kind = kind.map(|(kind, _)| kind);
            let all = kind.as_ref().map_or(&KINDS[..], std::slice::from_ref);
            let may_be = |what: &String| all.iter().any(|it| kinds::may_be_without(*it, what));
            if !set.without.iter().flatten().all(may_be) {
                return Err(no::WITHOUT);
            }
            if !set.without.iter().flatten().all(|it| kinds::is_spelled(it)) {
                return Err(no::PART);
            }
            let without = set.without.iter().flatten();
            let distinct: BTreeSet<_> = without.clone().collect();
            if distinct.len() != without.count() {
                return Err(no::KEY_TWICE);
            }
        }
        Op::Place(place) => is_put(&place.node, Some(&place.at))?,
        Op::Remove(_) | Op::Bring(_) | Op::Undo(_) => {}
    }
    Ok(())
}

/// Holds what is said of `node` to going together, and to holding on to
/// something else.
fn says_of_one(node: &str, is: Option<&Kind>, has_rect: bool) -> Result<(), Refusal> {
    let Some(is) = is else {
        return Ok(());
    };
    let (kind, props) = kinds::untyped(is).ok_or(no::INCONSISTENT)?;
    if has_rect && kinds::has_no_rect(kind) {
        return Err(no::NO_RECTANGLE);
    }
    let mut held = kinds::values(&props).filter_map(|(what, value)| kinds::holding(what, value));
    if held.any(|it| it.node == node) {
        return Err(no::HOLDS_ITSELF);
    }
    needs::goes_together(is)
}

/// Fails unless each row that `is` gives says what it is `said` to.
fn has_cells(is: Option<&Kind>, said: impl Fn(&TableRowsItem) -> bool) -> Result<(), Refusal> {
    let Some(Kind::Table(table)) = is else {
        return Ok(());
    };
    let rows = table.rows.iter().flatten();
    if rows.into_iter().all(said) {
        return Ok(());
    }
    Err(no::ROW)
}

fn is_beside(node: &str, beside: Option<&String>) -> Result<(), Refusal> {
    if beside.is_some_and(|it| it == node) {
        return Err(no::HOLDS_ITSELF);
    }
    Ok(())
}

/// Fails for a node that would be in or after itself.
fn is_put(node: &str, at: Option<&Spot>) -> Result<(), Refusal> {
    if at.is_some_and(|it| it.inside.as_deref() == Some(node)) {
        return Err(no::INSIDE_ITSELF);
    }
    is_beside(node, at.and_then(|it| it.after.as_ref()))
}

/// Whether `text` has only what a person would see where it stands.
pub(crate) fn is_shown(text: &str) -> bool {
    text.chars().all(|c| {
        let turns = matches!(c, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}');
        !turns && (!c.is_control() || matches!(c, '\n' | '\t'))
    })
}

fn is_color(text: &str) -> bool {
    let hex = |digits: &str| {
        digits.len() == 6
            && digits
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    };
    text.strip_prefix('#')
        .map_or_else(|| THEME.contains(&text), hex)
}

/// Holds a value of an operation, held as `name`, to what its schema does not
/// say: how a name, a colour and a digest are spelled, and that every text
/// can be shown.
fn reads(name: Option<&str>, value: &Json) -> Result<(), Refusal> {
    match value {
        Json::Null | Json::Bool(_) | Json::Number(_) => Ok(()),
        Json::String(text) => {
            if !is_shown(text) {
                return Err(no::TEXT);
            }
            match name {
                Some("node" | "inside" | "after" | "remove" | "of" | "opens_at" | "texture") => {
                    NodeId::parse(text).map(drop).map_err(|_| no::NAME)
                }
                Some("asset" | "key" | "param" | "block" | "sort_by") => {
                    Key::parse(text).map(drop).map_err(|_| no::NAME)
                }
                Some("color" | "fill" | "glow" | "line" | "sky") if !is_color(text) => {
                    Err(no::COLOR)
                }
                Some("made_from") => Digest::parse(text).map(drop).map_err(|_| no::DIGEST),
                _ => Ok(()),
            }
        }
        Json::Array(items) => {
            if let Some(list) = name.filter(|name| is_keyed(name)) {
                let keys: Vec<_> = items.iter().filter_map(|it| key_of(list, it)).collect();
                let distinct: BTreeSet<_> = keys.iter().collect();
                if distinct.len() != keys.len() {
                    return Err(no::KEY_TWICE);
                }
            }
            items.iter().try_for_each(|item| reads(None, item))
        }
        Json::Object(held) => held
            .iter()
            .try_for_each(|(name, value)| reads(Some(name), value)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const THREAD: &str = "thr_01a09fee-045b-770b-b745-a62792bb8798";

    fn checked(ops: Json) -> Result<Checked, Refusal> {
        let args = json!({ "thread": THREAD, "base": 0, "ops": ops });
        check(&prima::op::read(&args.to_string()).unwrap()).map(Stated::works_out)
    }

    fn reason(ops: Json) -> String {
        let why = checked(ops).unwrap_err();
        why.reason.as_str().to_owned()
    }

    fn note(node: &str, text: &str) -> Json {
        json!({ "add": { "node": node, "is": { "note": { "text": text } } } })
    }

    #[test]
    fn a_batch_is_held_to_what_its_schema_does_not_say() {
        assert!(checked(json!([note("a", "Hi\n\tthere"), note("b", "é")])).is_ok());
        for (ops, why) in [
            (json!([note("A", "")]), "name_unreadable"),
            (json!([note("a", "\u{0}")]), "text_unshown"),
            (json!([note("a", "x\u{202e}y")]), "text_unshown"),
            (json!([note("a", ""), note("a", "")]), "node_added_twice"),
            (json!([{ "undo": 1 }, note("a", "")]), "undo_not_alone"),
            (json!([{ "remove": "a b" }]), "name_unreadable"),
            (
                json!([{ "place": { "node": "a", "at": { "inside": "B" } } }]),
                "name_unreadable",
            ),
            (
                json!([{ "set": { "node": "a", "to": { "note": { "fill": "url(x)" } } } }]),
                "color_unknown",
            ),
            (
                json!([{ "set": { "node": "a", "to": { "note": { "fill": "#FFFFFF" } } } }]),
                "color_unknown",
            ),
            (
                json!([{ "set": { "node": "a", "to": { "table": {
                    "rows": [{ "key": "a" }, { "key": "a" }] } } } }]),
                "key_given_twice",
            ),
            (
                json!([{ "set": { "node": "a", "to": { "model": {
                    "parts": [{ "node_index": 1 }, { "node_index": 1 }] } } } }]),
                "key_given_twice",
            ),
            (
                json!([{ "set": { "node": "a", "without": ["text", "text"] } }]),
                "key_given_twice",
            ),
            (
                json!([{ "set": { "node": "a", "without": ["parts.03"] } }]),
                "part_unreadable",
            ),
            (
                json!([{ "set": { "node": "a", "to": { "model": {
                    "made_from": format!("sha256:{}", "A".repeat(64)) } } } }]),
                "digest_unreadable",
            ),
            (
                json!([{ "bring": { "asset": "a/b", "file": "data/a.glb", "seen": 1 } }]),
                "name_unreadable",
            ),
        ] {
            assert_eq!(reason(ops.clone()), why, "{ops}");
        }
        // It says where, and nothing of what was written there.
        let why = checked(json!([note("a", ""), note("b", "secret\u{7}")])).unwrap_err();
        assert!(why.message.starts_with("Operation 2: "));
        assert!(!why.message.contains("secret"));
    }

    /// Each file is read, looked into and copied before anything is written,
    /// so more than a canvas ever holds are refused before the first.
    #[test]
    fn a_batch_brings_in_no_more_files_than_a_canvas_holds() {
        let brings = |count: usize| {
            let bring = |nth: usize| {
                let (asset, file) = (format!("a{nth}"), format!("data/{nth}.png"));
                json!({ "bring": { "asset": asset, "file": file, "seen": 1 } })
            };
            Json::Array((0..count).map(bring).collect())
        };
        assert_eq!(checked(brings(64)).unwrap().brings().count(), 64);
        assert_eq!(reason(brings(65)), "too_many_assets");
        // Nor does it help to say one of them over and over.
        let same = vec![brings(1)[0].clone(); 65];
        assert_eq!(reason(json!(same)), "too_many_assets");
    }

    #[test]
    fn a_batch_past_its_size_is_refused_whole() {
        let ops = |count: usize| {
            let ops = (0..count).map(|nth| note(&format!("n{nth}"), &"a".repeat(4_000)));
            Json::Array(ops.collect())
        };
        assert!(checked(ops(32)).is_ok());
        assert_eq!(reason(ops(33)), "batch_too_long");
    }
}
