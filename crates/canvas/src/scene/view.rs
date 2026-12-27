// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A node as every reader is told it, with what the home works out of it.

use std::collections::BTreeSet;

use prima::canvas::NodeId;
use serde_json::Value as Json;

use crate::ops::canvas::{
    self as wire, Kind, MeasureAlong, NodeView, NodeViewActed, Outlined, OutlinedKind, Placed,
    Pose, Vector,
};
use crate::scene::doc::{Doc, Node};
use crate::scene::{digests, kinds};

/// The longest a number of the wire is written.
const LARGEST: u64 = 9_007_199_254_740_991;

fn common<T: serde::de::DeserializeOwned>(node: &Node, name: &str) -> Option<T> {
    serde_json::from_value(node.props().get(name)?.clone()).ok()
}

/// `node` as it is told. None for one whose properties do not read as its
/// kind, which nothing that was committed is.
pub(crate) fn view(doc: &Doc, node: &Node) -> Option<NodeView> {
    let named = Named {
        face: digests::face(doc, node).map(|it| it.to_string()),
        geometry: digests::geometry(node).map(|it| it.to_string()),
        source: digests::source(node).map(|it| it.to_string()),
    };
    named_by(doc, node, named)
}

/// What says of a node that it is still the one somebody saw.
struct Named {
    face: Option<String>,
    geometry: Option<String>,
    source: Option<String>,
}

fn named_by(doc: &Doc, node: &Node, named: Named) -> Option<NodeView> {
    let Named {
        face,
        geometry,
        source,
    } = named;
    let shows = node.text("asset").is_some();
    let made_from = node.text("made_from");
    let stale = source.as_deref().filter(|_| shows);
    let stale = stale.map(|source| made_from != Some(source));
    Some(NodeView {
        acted: node.used.map(|used| NodeViewActed {
            last: used.last,
            people: used.people,
        }),
        align_to: common(node, "align_to"),
        by: node.by.wire(),
        changed: node.changed,
        face,
        geometry,
        hidden: common(node, "hidden"),
        inside: node.inside.as_ref().map(NodeId::to_string),
        is: node.is()?,
        length: length(doc, node),
        locked: common(node, "locked"),
        made: node.made,
        name: common(node, "name"),
        node: node.id.to_string(),
        order: node.order,
        rect: node.placed.clone(),
        source,
        stale,
    })
}

pub(crate) fn outlined(node: &Node) -> Outlined {
    Outlined {
        changed: node.changed,
        inside: node.inside.as_ref().map(NodeId::to_string),
        kind: node.kind,
        name: common(node, "name"),
        node: node.id.to_string(),
        rect: node.placed.clone(),
    }
}

/// How many bytes `value` is as JSON.
pub(crate) fn bytes(value: &impl serde::Serialize) -> usize {
    serde_json::to_string(value).map_or(usize::MAX, |text| text.len())
}

/// How long `node` is told at the most, whatever becomes of what is around
/// it: with every member the home works out at its longest, and the facts of
/// each asset it names.
pub(crate) fn longest(doc: &Doc, node: &Node) -> usize {
    // Each is as long whatever it is of.
    let digest = || "0".repeat("sha256:".len() + 64);
    let is_control = kinds::is_control(node.kind);
    let has_shape = matches!(node.kind, OutlinedKind::Solid | OutlinedKind::Voxels);
    let named = Named {
        face: is_control.then(digest),
        geometry: has_shape.then(digest),
        source: node.value("recipe").map(|_| digest()),
    };
    let Some(mut view) = named_by(doc, node, named) else {
        return usize::MAX;
    };
    view.order = -(LARGEST as i64);
    (view.made, view.changed) = (LARGEST, LARGEST);
    view.rect = node.placed.is_some().then_some(Placed {
        x: -1_000_000,
        y: -1_000_000,
        w: 20_000,
        h: 20_000,
    });
    if is_control {
        view.acted = Some(NodeViewActed {
            last: LARGEST,
            people: 1_000,
        });
    }
    if node.kind == OutlinedKind::Measure {
        view.length = Some(LARGEST);
    }
    // `false` is the longer word.
    view.stale = view.stale.map(|_| false);
    let assets = node.assets.iter().filter_map(|it| doc.assets.get(it));
    // Each with what stands between it and the next.
    bytes(&view) + 1 + assets.map(|it| bytes(&it.wire()) + 1).sum::<usize>()
}

/// Every asset that `nodes` show, once.
pub(crate) fn assets_of<'a>(
    doc: &Doc,
    nodes: impl IntoIterator<Item = &'a Node>,
) -> Vec<wire::Asset> {
    let named: BTreeSet<&String> = nodes.into_iter().flat_map(|it| &it.assets).collect();
    let assets = named.into_iter().filter_map(|it| doc.assets.get(it));
    assets.map(|it| it.wire()).collect()
}

// Where something is in its scene: each turn and place in thousandths and
// micrometres, worked out in the one arithmetic every machine has alike.

type Vec3 = [f64; 3];

fn vector(at: &Vector) -> Vec3 {
    [at.x as f64, at.y as f64, at.z as f64]
}

fn whole(at: Vec3) -> Vector {
    // A place past the end of a scene is told at its end.
    let axis = |along: f64| (along.round() as i64).clamp(-10_000_000_000, 10_000_000_000);
    Vector {
        x: axis(at[0]),
        y: axis(at[1]),
        z: axis(at[2]),
    }
}

/// The sine and the cosine of `at` thousandths of a degree, by the same few
/// sums and products wherever it runs: no two libraries agree on theirs to
/// the last digit.
fn turned(at: i64) -> (f64, f64) {
    let at = at.rem_euclid(360_000);
    let (quarter, rest) = (at / 90_000, at % 90_000);
    // Within an eighth of a turn, where the sum is as good as a number gets.
    let is_past = rest > 45_000;
    let near = if is_past { 90_000 - rest } else { rest };
    let x = near as f64 * (std::f64::consts::PI / 180_000.0);
    let square = x * x;
    let sum = |first: f64, begins: f64| {
        let (mut term, mut all, mut n) = (first, first, begins);
        for _ in 0..10 {
            term = -term * square / ((n + 1.0) * (n + 2.0));
            all += term;
            n += 2.0;
        }
        all
    };
    let (sin, cos) = (sum(x, 1.0), sum(1.0, 0.0));
    let (sin, cos) = if is_past { (cos, sin) } else { (sin, cos) };
    match quarter {
        0 => (sin, cos),
        1 => (cos, -sin),
        2 => (-sin, -cos),
        _ => (-cos, sin),
    }
}

/// `at` in the space that `pose` puts it in: made larger, then turned about
/// X, Y and Z, each about the node's own turned axes, then moved.
fn posed(pose: Option<&Pose>, at: Vec3) -> Vec3 {
    let Some(pose) = pose else {
        return at;
    };
    let scale = pose.scale.unwrap_or(1_000) as f64 / 1_000.0;
    let [mut x, mut y, mut z] = at.map(|along| along * scale);
    if let Some(turn) = &pose.turn {
        // Turned about its own axes one after the other, the last is the
        // first to be done to a place.
        let (sin, cos) = turned(turn.z);
        (x, y) = (x * cos - y * sin, x * sin + y * cos);
        let (sin, cos) = turned(turn.y);
        (x, z) = (x * cos + z * sin, z * cos - x * sin);
        let (sin, cos) = turned(turn.x);
        (y, z) = (y * cos - z * sin, y * sin + z * cos);
    }
    let by = pose.at.as_ref().map_or([0.0; 3], vector);
    [x + by[0], y + by[1], z + by[2]]
}

fn pose_of(node: &Node) -> Option<Pose> {
    common(node, "pose")
}

/// The place `at` of the node's own space, in the space of its scene.
pub(crate) fn in_scene(doc: &Doc, node: &Node, at: &Vector) -> Vector {
    let poses = [node].into_iter().chain(doc.above(&node.id));
    let place = poses
        .take_while(|it| it.kind != OutlinedKind::Scene)
        .fold(vector(at), |at, it| posed(pose_of(it).as_ref(), at));
    whole(place)
}

/// How long a measure is, in micrometres: between its two ends as they are
/// now, or along one axis of the scene.
fn length(doc: &Doc, node: &Node) -> Option<u64> {
    let Kind::Measure(measure) = node.is().filter(|_| node.kind == OutlinedKind::Measure)? else {
        return None;
    };
    let end = |hold: &Option<wire::Hold>| {
        let hold = hold.as_ref()?;
        let held = doc.get(&NodeId::parse(&hold.node).ok()?)?;
        Some(in_scene(doc, held, hold.point.as_ref()?))
    };
    let (from, to) = (end(&measure.from)?, end(&measure.to)?);
    let along = [to.x - from.x, to.y - from.y, to.z - from.z];
    let [x, y, z] = along.map(|it| i128::from(it.unsigned_abs()));
    let long = match measure.along.unwrap_or(MeasureAlong::Straight) {
        MeasureAlong::Straight => root(x * x + y * y + z * z),
        MeasureAlong::X => x,
        MeasureAlong::Y => y,
        MeasureAlong::Z => z,
    };
    u64::try_from(long).ok()
}

/// The greatest whole number whose square is no more than `of`.
fn root(of: i128) -> i128 {
    let (mut low, mut high) = (0_i128, 1_i128 << 40);
    while low < high {
        let middle = (low + high + 1) / 2;
        if middle * middle <= of {
            low = middle;
        } else {
            high = middle - 1;
        }
    }
    low
}

/// Every property of `node` as the disclosure of a batch shows it.
pub(crate) fn props_as_json(node: &Node) -> Json {
    Json::Object(node.props().clone())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ops::canvas::Turn;

    #[test]
    fn a_turn_is_as_long_as_it_was() {
        for (at, sin, cos) in [
            (0, 0.0, 1.0),
            (30_000, 0.5, 0.75_f64.sqrt()),
            (45_000, 0.5_f64.sqrt(), 0.5_f64.sqrt()),
            (90_000, 1.0, 0.0),
            (135_000, 0.5_f64.sqrt(), -(0.5_f64.sqrt())),
            (180_000, 0.0, -1.0),
            (270_000, -1.0, 0.0),
            (-90_000, -1.0, 0.0),
            (360_000, 0.0, 1.0),
        ] {
            let (s, c) = turned(at);
            assert!((s - sin).abs() < 1e-12 && (c - cos).abs() < 1e-12, "{at}");
        }
        for at in (-360_000..360_000).step_by(997) {
            let (s, c) = turned(at);
            assert!((s * s + c * c - 1.0).abs() < 1e-12, "{at}");
            let radians = (at as f64 / 1_000.0).to_radians();
            assert!((s - radians.sin()).abs() < 1e-9, "{at}");
        }
    }

    #[test]
    fn a_node_turns_about_its_own_axes_in_order() {
        let turn = |x, y, z| Pose {
            at: Some(Vector { x: 10, y: 0, z: 0 }),
            scale: Some(2_000),
            turn: Some(Turn { x, y, z }),
        };
        let at = |pose: &Pose, at: Vec3| {
            let Vector { x, y, z } = whole(posed(Some(pose), at));
            [x, y, z]
        };
        // About X, what was up looks forward.
        assert_eq!(at(&turn(90_000, 0, 0), [0.0, 5.0, 0.0]), [10, 0, 10]);
        assert_eq!(at(&turn(0, 90_000, 0), [5.0, 0.0, 0.0]), [10, 0, -10]);
        assert_eq!(at(&turn(0, 0, 90_000), [5.0, 0.0, 0.0]), [10, 10, 0]);
        // About X and then about its own Y: its own X ends up along up.
        assert_eq!(at(&turn(90_000, 90_000, 0), [5.0, 0.0, 0.0]), [10, 10, 0]);
        assert_eq!(
            whole([1e12, -1e12, 0.4]),
            Vector {
                x: 10_000_000_000,
                y: -10_000_000_000,
                z: 0
            }
        );
    }

    #[test]
    fn a_length_is_rounded_down() {
        for (of, is) in [(0, 0), (1, 1), (3, 1), (4, 2), (99, 9), (100, 10)] {
            assert_eq!(root(of), is);
        }
        let most = 3 * 20_000_000_000_i128 * 20_000_000_000;
        assert_eq!(root(most), 34_641_016_151);
    }
}
