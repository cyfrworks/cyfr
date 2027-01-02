// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Where everything on the board is: from the relations its writers stated,
//! and from content whose size needs no font. The same document has the same
//! rectangles on every machine, for this is whole numbers alone.
//!
//! Four passes, each settling what the next one needs: own widths from the
//! inside out, settled widths from the outside in, heights from the inside
//! out, and places. No width depends on a height, and none goes back. Then
//! come the connectors, between ends that are where they are.

use std::collections::{BTreeMap, BTreeSet};

use prima::canvas::NodeId;

use crate::ops::canvas::{
    Align, AlignLineUp, AlignSide, FormFieldsItemAsks, Hold, HoldSide, Kind, Layout, LayoutFlow,
    LayoutLineUp, OutlinedKind, Placed, Rect, Stroke, StrokePen,
};
use crate::scene::doc::{Doc, Node};
use crate::scene::kinds;

const PAD: i64 = 16;
const GAP: i64 = 8;
const COLUMNS: i64 = 2;
/// One part of a node and the next are this far apart.
const BETWEEN: i64 = 8;
const LINE: i64 = 20;
const TITLE: i64 = 28;
const CHOICE: i64 = 28;
const FIELD: i64 = 36;
const SHOWN_TILE: i64 = 160;
const CELL: i64 = 8;
const LARGEST_SIDE: i64 = 20_000;
/// How high content is at the least, and at the most where nothing is inside.
const LOW: i64 = 40;
const HIGH: i64 = 1_200;
const WIDEST_PICTURE: i64 = 640;
const FURTHEST: i64 = 1_000_000;
/// How many properties an inspector shows where it does not say.
const SHOWN: i64 = 8;

fn side(length: i64) -> i64 {
    length.clamp(1, LARGEST_SIDE)
}

fn place(at: i64) -> i64 {
    at.clamp(-FURTHEST, FURTHEST)
}

/// How many lines `text` takes in a node `width` wide. A character below
/// U+1100 is one cell and any other two, and a cell is 8 units wide.
fn lines(text: &str, width: i64) -> i64 {
    let fit = ((width - 2 * PAD).div_euclid(CELL)).max(1);
    let line = |line: &str| {
        let cells = line.chars().map(|c| if c < '\u{1100}' { 1 } else { 2 });
        let cells: i64 = cells.sum();
        cells.div_euclid(fit) + i64::from(cells.rem_euclid(fit) > 0)
    };
    text.split('\n').map(|it| line(it).max(1)).sum()
}

/// One node as the layout needs it.
struct Box {
    id: NodeId,
    kind: OutlinedKind,
    is: Kind,
    rect: Rect,
    align: Option<Align>,
    /// What is inside it and takes a place, in its order.
    inside: Vec<usize>,
    flow: Flow,
    /// Of an image: the edges of its picture.
    picture: Option<(i64, i64)>,
    own: i64,
    width: i64,
    height: i64,
    at: (i64, i64),
}

/// A container's layout with what it leaves out.
#[derive(Clone, Copy)]
struct Flow {
    flow: LayoutFlow,
    columns: i64,
    gap: i64,
    pad: i64,
    line_up: LayoutLineUp,
}

impl Flow {
    fn of(container: &Node) -> Self {
        let layout = container.value("layout").cloned();
        let layout = layout.and_then(|it| serde_json::from_value(it).ok());
        let layout: Option<&Layout> = layout.as_ref();
        let or = |given: Option<u64>, otherwise: i64| {
            given.map_or(otherwise, |it| i64::try_from(it).unwrap_or(LARGEST_SIDE))
        };
        Self {
            flow: layout.map_or(LayoutFlow::Free, |it| it.flow),
            columns: or(layout.and_then(|it| it.columns), COLUMNS).max(1),
            gap: or(layout.and_then(|it| it.gap), GAP),
            pad: or(layout.and_then(|it| it.pad), PAD),
            line_up: layout
                .and_then(|it| it.line_up)
                .unwrap_or(LayoutLineUp::Start),
        }
    }
}

/// How far `length` begins into `room` it is lined up in. Where none is left
/// over it begins at the start.
fn lined_up(line_up: LayoutLineUp, room: i64, length: i64) -> i64 {
    let left = (room - length).max(0);
    match line_up {
        LayoutLineUp::Start | LayoutLineUp::Stretch => 0,
        LayoutLineUp::Center => left.div_euclid(2),
        LayoutLineUp::End => left,
    }
}

/// The boxes of one node on the board and all inside it, each after what it
/// is inside.
struct Tree {
    boxes: Vec<Box>,
}

impl Tree {
    fn of(doc: &Doc, top: &Node) -> Self {
        let mut nodes = vec![top];
        if top.kind != OutlinedKind::Scene {
            // Nothing in a scene has a rectangle.
            nodes.extend(
                doc.below(&top.id)
                    .into_iter()
                    .filter(|node| !doc.is_in_scene(&node.id)),
            );
        }
        nodes.retain(|node| node.kind != OutlinedKind::Connector);
        let place: BTreeMap<&NodeId, usize> =
            (0..).zip(&nodes).map(|(at, node)| (&node.id, at)).collect();
        let boxes = nodes.iter().filter_map(|node| {
            let within = doc.within(Some(&node.id));
            let common = |name: &str| node.props().get(name).cloned();
            let is = node.is()?;
            let flow = Flow::of(node);
            let asset = node.text("asset").and_then(|it| doc.assets.get(it));
            let edges = asset.and_then(|it| it.edges);
            let edge = |it: u64| i64::try_from(it).unwrap_or(LARGEST_SIDE);
            Some(Box {
                id: node.id.clone(),
                kind: node.kind,
                is,
                rect: common("rect")
                    .and_then(|it| serde_json::from_value(it).ok())
                    .unwrap_or(Rect {
                        h: None,
                        w: None,
                        x: None,
                        y: None,
                    }),
                align: common("align_to").and_then(|it| serde_json::from_value(it).ok()),
                inside: within.filter_map(|it| place.get(&it.id).copied()).collect(),
                flow,
                picture: edges.map(|(w, h)| (edge(w).max(1), edge(h).max(1))),
                own: 0,
                width: 0,
                height: 0,
                at: (0, 0),
            })
        });
        Self {
            boxes: boxes.collect(),
        }
    }

    fn lay(&mut self) {
        let all = self.boxes.len();
        for at in (0..all).rev() {
            self.boxes[at].own = self.own_width(at);
        }
        if let Some(top) = self.boxes.first_mut() {
            top.width = top.own;
        }
        for at in 0..all {
            self.settles_within(at);
        }
        for at in (0..all).rev() {
            self.boxes[at].height = self.high(at);
            self.stretches_row(at);
        }
        for at in 0..all {
            self.places_within(at);
        }
    }

    /// The width that is written, or that its kind or its content gives it.
    fn own_width(&self, at: usize) -> i64 {
        let node = &self.boxes[at];
        if let Some(written) = node.rect.w {
            return side(i64::try_from(written).unwrap_or(LARGEST_SIDE));
        }
        side(match (&node.is, node.picture) {
            (Kind::Image(_), Some((width, _))) => width.min(WIDEST_PICTURE),
            (Kind::Stroke(stroke), _) => reach(stroke, 0),
            (Kind::Group(_), _) if !node.inside.is_empty() => {
                let Flow {
                    flow,
                    columns,
                    gap,
                    pad,
                    ..
                } = node.flow;
                let own = || node.inside.iter().map(|it| self.boxes[*it].own);
                let widest = own().max().unwrap_or(0);
                let count = node.inside.len() as i64;
                let content = match flow {
                    LayoutFlow::Stack => widest,
                    LayoutFlow::Row => own().sum::<i64>() + (count - 1) * gap,
                    LayoutFlow::Grid => columns * widest + (columns - 1) * gap,
                    LayoutFlow::Free => {
                        let places = self.free(&node.inside, |it| (it.own, 0));
                        let reaches = node.inside.iter().zip(places);
                        let reaches = reaches.filter(|(_, (x, _))| *x >= 0);
                        let reach = reaches.map(|(it, (x, _))| x + self.boxes[*it].own);
                        reach.max().unwrap_or(0)
                    }
                };
                content + 2 * pad
            }
            _ => kinds::made(node.kind).0,
        })
    }

    /// The room inside the node `at` from side to side.
    fn inner(&self, at: usize) -> i64 {
        self.boxes[at].width - 2 * self.boxes[at].flow.pad
    }

    /// How wide one column of the grid `at` is.
    fn column(&self, at: usize) -> i64 {
        let Flow { columns, gap, .. } = self.boxes[at].flow;
        (self.inner(at) - (columns - 1) * gap)
            .div_euclid(columns)
            .max(1)
    }

    /// Settles the width of everything directly inside `at`, whose own is.
    fn settles_within(&mut self, at: usize) {
        let flow = self.boxes[at].flow;
        let room = match flow.flow {
            LayoutFlow::Stack => Some(self.inner(at).max(1)),
            LayoutFlow::Grid => Some(self.column(at)),
            LayoutFlow::Row | LayoutFlow::Free => None,
        };
        let room = room.filter(|_| flow.line_up == LayoutLineUp::Stretch);
        for inside in self.boxes[at].inside.clone() {
            let inside = &mut self.boxes[inside];
            let room = room.filter(|_| inside.rect.w.is_none());
            inside.width = side(room.unwrap_or(inside.own));
        }
    }

    /// The parts of the node `at` above what is inside it, by their heights.
    fn parts(&self, at: usize) -> Vec<i64> {
        let node = &self.boxes[at];
        let title = |title: &Option<String>| title.as_ref().map(|_| TITLE);
        let text = |text: &Option<String>| text.as_ref().map(|text| LINE * lines(text, node.width));
        match &node.is {
            Kind::Box(it) => [
                title(&it.title),
                text(&it.text),
                it.shows.as_ref().map(|_| SHOWN_TILE),
            ]
            .into_iter()
            .flatten()
            .collect(),
            Kind::Group(it) => title(&it.title).into_iter().collect(),
            Kind::Form(it) => {
                let fields = it.fields.iter().flatten().map(|field| {
                    let picks = matches!(
                        field.asks,
                        Some(FormFieldsItemAsks::One | FormFieldsItemAsks::Many)
                    );
                    let choices = field.choices.as_ref().map_or(0, Vec::len) as i64;
                    LINE + if picks { CHOICE * choices } else { FIELD }
                });
                let send = it.send.as_ref().map(|_| FIELD);
                title(&it.title)
                    .into_iter()
                    .chain(fields)
                    .chain(send)
                    .collect()
            }
            Kind::Inspector(it) => {
                let shows = it.shows.as_ref().map_or(SHOWN, |it| it.len() as i64);
                let shown = (shows > 0).then_some(TITLE * shows);
                [Some(TITLE), shown].into_iter().flatten().collect()
            }
            Kind::Markdown(it) => text(&it.text).into_iter().collect(),
            Kind::Annotation(it) => text(&it.text).into_iter().collect(),
            _ => Vec::new(),
        }
    }

    /// Where what is inside the node `at` begins, from its top.
    fn begins(&self, at: usize) -> i64 {
        let above: i64 = self.parts(at).iter().map(|part| part + BETWEEN).sum();
        self.boxes[at].flow.pad + above
    }

    fn high(&self, at: usize) -> i64 {
        let node = &self.boxes[at];
        if let Some(written) = node.rect.h {
            return side(i64::try_from(written).unwrap_or(LARGEST_SIDE));
        }
        let (_, made) = kinds::made(node.kind);
        match (&node.is, node.picture) {
            (Kind::Image(_), Some((width, height))) => {
                return side((height * node.width).div_euclid(width));
            }
            (Kind::Stroke(stroke), _) => {
                return side(reach(stroke, 1));
            }
            (Kind::Group(_), _) if node.inside.is_empty() => return made,
            _ if made > 0 && !matches!(node.is, Kind::Group(_)) => return made,
            _ => {}
        }
        let mut parts = self.parts(at);
        if !node.inside.is_empty() {
            parts.push(self.content(at));
        }
        let between = BETWEEN * (parts.len() as i64 - 1).max(0);
        let content = 2 * node.flow.pad + parts.iter().sum::<i64>() + between;
        let most = if kinds::is_container(node.kind) {
            LARGEST_SIDE
        } else {
            HIGH
        };
        content.clamp(LOW, most)
    }

    /// How high what is inside the node `at` is, as its layout leaves it.
    fn content(&self, at: usize) -> i64 {
        let node = &self.boxes[at];
        let high = |it: &usize| self.boxes[*it].height;
        match node.flow.flow {
            LayoutFlow::Stack => {
                let gaps = (node.inside.len() as i64 - 1) * node.flow.gap;
                node.inside.iter().map(high).sum::<i64>() + gaps
            }
            LayoutFlow::Row => node.inside.iter().map(high).max().unwrap_or(0),
            LayoutFlow::Grid => {
                let rows = self.grid_lines(at);
                let gaps = (rows.len() as i64 - 1) * node.flow.gap;
                rows.iter().sum::<i64>() + gaps
            }
            LayoutFlow::Free => {
                let places = self.free(&node.inside, |it| (it.width, it.height));
                let reach = node.inside.iter().zip(places);
                let reach = reach.filter(|(_, (_, y))| *y >= 0);
                let reach = reach.map(|(it, (_, y))| y + high(it));
                reach.max().unwrap_or(0)
            }
        }
    }

    /// How high each line of the grid `at` is: as its tallest.
    fn grid_lines(&self, at: usize) -> Vec<i64> {
        let node = &self.boxes[at];
        let columns = usize::try_from(node.flow.columns).unwrap_or(1);
        let line = |line: &[usize]| {
            let high = line.iter().map(|it| self.boxes[*it].height);
            high.max().unwrap_or(0)
        };
        node.inside.chunks(columns).map(line).collect()
    }

    /// Has everything in the row `at` that nobody gave a height be as high as
    /// its tallest, where it is stretched.
    fn stretches_row(&mut self, at: usize) {
        let flow = self.boxes[at].flow;
        if flow.flow != LayoutFlow::Row || flow.line_up != LayoutLineUp::Stretch {
            return;
        }
        let inside = self.boxes[at].inside.clone();
        let tallest = inside.iter().map(|it| self.boxes[*it].height).max();
        for it in inside {
            let node = &mut self.boxes[it];
            if let Some(tallest) = tallest.filter(|_| node.rect.h.is_none()) {
                node.height = tallest;
            }
        }
    }

    fn places_within(&mut self, at: usize) {
        let node = &self.boxes[at];
        let (inside, flow) = (node.inside.clone(), node.flow);
        let (pad, gap) = (flow.pad, flow.gap);
        let sizes = |it: usize| (self.boxes[it].width, self.boxes[it].height);
        let top = self.begins(at);
        let places: Vec<(i64, i64)> = match flow.flow {
            LayoutFlow::Free => self.free(&inside, |it| (it.width, it.height)),
            LayoutFlow::Stack => {
                let (room, mut y) = (self.inner(at), top);
                let mut places = Vec::new();
                for it in &inside {
                    let (width, height) = sizes(*it);
                    places.push((pad + lined_up(flow.line_up, room, width), y));
                    y += height + gap;
                }
                places
            }
            LayoutFlow::Row => {
                let room = self.content(at);
                let mut x = pad;
                let mut places = Vec::new();
                for it in &inside {
                    let (width, height) = sizes(*it);
                    places.push((x, top + lined_up(flow.line_up, room, height)));
                    x += width + gap;
                }
                places
            }
            LayoutFlow::Grid => {
                let (column, mut y) = (self.column(at), top);
                let columns = usize::try_from(flow.columns).unwrap_or(1);
                let mut places = Vec::new();
                for (line, high) in inside.chunks(columns).zip(self.grid_lines(at)) {
                    for (nth, it) in (0..).zip(line) {
                        let (width, _) = sizes(*it);
                        let x = pad + nth * (column + gap);
                        places.push((x + lined_up(flow.line_up, column, width), y));
                    }
                    y += high + gap;
                }
                places
            }
        };
        for (it, (x, y)) in inside.into_iter().zip(places) {
            self.boxes[it].at = (place(x), place(y));
        }
    }

    /// Where each of `inside` is in a free container, by its size: where it
    /// is written to be, or beside what it is aligned to.
    fn free(&self, inside: &[usize], size: impl Fn(&Box) -> (i64, i64)) -> Vec<(i64, i64)> {
        let nodes: Vec<&Box> = inside.iter().map(|it| &self.boxes[*it]).collect();
        let free: Vec<Free<'_>> = nodes
            .iter()
            .map(|node| Free {
                id: &node.id,
                at: (node.rect.x.unwrap_or(0), node.rect.y.unwrap_or(0)),
                size: size(node),
                align: node.align.as_ref(),
            })
            .collect();
        aligned(&free)
    }
}

/// How wide the line of a stroke is that says nothing of it, by what it is drawn
/// with (`canvas_bounds.json`).
pub(crate) const PEN_WIDTH: u64 = 2;
pub(crate) const MARKER_WIDTH: u64 = 5;

/// How far the points of a stroke reach along one axis, with its line.
fn reach(stroke: &Stroke, axis: usize) -> i64 {
    let points = stroke.points.as_deref().unwrap_or_default();
    let along = points.iter().skip(axis).step_by(2);
    let width = match stroke.pen {
        Some(StrokePen::Marker) => MARKER_WIDTH,
        Some(StrokePen::Pen) | None => PEN_WIDTH,
    };
    let furthest = along.max().copied().unwrap_or(0) + stroke.width.unwrap_or(width);
    i64::try_from(furthest).unwrap_or(LARGEST_SIDE)
}

/// One node among others that each say where they are.
struct Free<'a> {
    id: &'a NodeId,
    at: (i64, i64),
    size: (i64, i64),
    align: Option<&'a Align>,
}

/// Where each of `nodes` is, in their order: those aligned to another after
/// that one. One whose target is not among them is where it is written to be.
fn aligned(nodes: &[Free<'_>]) -> Vec<(i64, i64)> {
    let by_id: BTreeMap<&str, usize> = (0..)
        .zip(nodes)
        .map(|(at, node)| (node.id.as_str(), at))
        .collect();
    let target = |at: usize| by_id.get(nodes[at].align?.node.as_str()).copied();
    let mut places: Vec<Option<(i64, i64)>> = vec![None; nodes.len()];
    for start in 0..nodes.len() {
        // The chain of what it waits for. None comes back to itself, and one
        // that was stored so ends where it has been.
        let mut chain = vec![start];
        while let Some(next) = chain.last().and_then(|at| target(*at)) {
            if places[next].is_some() || chain.contains(&next) {
                break;
            }
            chain.push(next);
        }
        for at in chain.into_iter().rev() {
            let node = &nodes[at];
            let beside = target(at).and_then(|to| Some((places[to]?, nodes[to].size)));
            places[at] = Some(match (node.align, beside) {
                (Some(align), Some(beside)) => beside_of(align, beside, node.size),
                _ => node.at,
            });
        }
    }
    places.into_iter().map(Option::unwrap_or_default).collect()
}

/// Where something of `size` is, that `align` puts beside what is at `at` and
/// `of` that size.
fn beside_of(
    align: &Align,
    ((x, y), of): ((i64, i64), (i64, i64)),
    size: (i64, i64),
) -> (i64, i64) {
    let gap = align.gap.map_or(GAP, |it| i64::try_from(it).unwrap_or(GAP));
    let line = |from: i64, room: i64, length: i64| match align.line_up {
        None | Some(AlignLineUp::Start) => from,
        Some(AlignLineUp::Center) => from + (room - length).div_euclid(2),
        Some(AlignLineUp::End) => from + room - length,
    };
    let across = line(x, of.0, size.0);
    let down = line(y, of.1, size.1);
    match align.side {
        AlignSide::Above => (across, y - gap - size.1),
        AlignSide::Below => (across, y + of.1 + gap),
        AlignSide::LeftOf => (x - gap - size.0, down),
        AlignSide::RightOf => (x + of.0 + gap, down),
        AlignSide::Over => (across, down),
    }
}

/// How far a node was seen: when it was, the first it comes back to, and
/// whether what it is placed by is still being gone through.
struct Seen {
    nth: usize,
    first: usize,
    is_open: bool,
}

/// Every ring of nodes, one of them of `touched`, where each is placed by the
/// next: none of those would be anywhere. A node and a way from it are gone
/// through once, however many of them were touched.
pub(crate) fn rings(doc: &Doc, touched: &BTreeSet<NodeId>) -> Vec<BTreeSet<NodeId>> {
    let placed_by = |id: &NodeId| -> Vec<NodeId> {
        let beside = aligned_to(doc, id).into_iter();
        beside.chain(connected(doc, id)).collect()
    };
    let (mut seen, mut open) = (BTreeMap::<NodeId, Seen>::new(), Vec::new());
    let mut rings = Vec::new();
    for start in touched {
        let mut path: Vec<(NodeId, Vec<NodeId>)> = Vec::new();
        let mut next = Some(start.clone());
        loop {
            if let Some(id) = next.take().filter(|id| !seen.contains_key(id)) {
                let nth = seen.len();
                let is_seen = Seen {
                    nth,
                    first: nth,
                    is_open: true,
                };
                seen.insert(id.clone(), is_seen);
                open.push(id.clone());
                let ways = placed_by(&id);
                path.push((id, ways));
            }
            let Some((id, ways)) = path.last_mut() else {
                break;
            };
            if let Some(to) = ways.pop() {
                let back = seen.get(&to).filter(|it| it.is_open).map(|it| it.nth);
                if let Some(at) = seen.get_mut(id) {
                    at.first = at.first.min(back.unwrap_or(at.first));
                }
                next = Some(to);
                continue;
            }
            let id = id.clone();
            path.pop();
            let Some(Seen { nth, first, .. }) = seen.get(&id) else {
                break;
            };
            let (nth, first) = (*nth, *first);
            if let Some(before) = path.last().and_then(|(it, _)| seen.get_mut(it)) {
                before.first = before.first.min(first);
            }
            if first < nth {
                continue;
            }
            // Nothing it is placed by comes back to anything before it.
            let from = open.iter().rposition(|it| *it == id).unwrap_or(open.len());
            let ring: BTreeSet<NodeId> = open.drain(from..).collect();
            for id in &ring {
                if let Some(it) = seen.get_mut(id) {
                    it.is_open = false;
                }
            }
            if ring.len() > 1 && ring.iter().any(|id| touched.contains(id)) {
                rings.push(ring);
            }
        }
    }
    rings
}

/// What `id` is aligned to, where it has an effect: beside it in the same
/// container.
fn aligned_to(doc: &Doc, id: &NodeId) -> Option<NodeId> {
    let node = doc.get(id)?;
    let to = node.value("align_to")?.get("node")?.as_str()?;
    let to = doc.get(&NodeId::parse(to).ok()?)?;
    (to.inside == node.inside).then(|| to.id.clone())
}

/// The connectors that the connector `id` ends on.
fn connected(doc: &Doc, id: &NodeId) -> Vec<NodeId> {
    let node = doc.get(id).filter(|it| it.kind == OutlinedKind::Connector);
    let held = node.into_iter().flat_map(|it| &it.holds);
    let held = held.filter_map(|it| doc.get(it));
    let held = held.filter(|it| it.kind == OutlinedKind::Connector);
    held.map(|it| it.id.clone()).collect()
}

/// Whether how wide or how high `node` is, is for its container to say.
fn is_stretched(doc: &Doc, node: &Node) -> bool {
    let container = node.inside.as_ref().and_then(|it| doc.get(it));
    let Some(Flow { flow, line_up, .. }) = container.map(Flow::of) else {
        return false;
    };
    let is_written = |side: &str| node.value("rect").is_some_and(|it| it.get(side).is_some());
    line_up == LayoutLineUp::Stretch
        && match flow {
            LayoutFlow::Stack | LayoutFlow::Grid => !is_written("w"),
            LayoutFlow::Row => !is_written("h"),
            LayoutFlow::Free => false,
        }
}

/// Lays out the container of each node that was touched, put or taken, then
/// the one above that, and goes no further than the first that is as large as
/// it was: nothing above it has anything to go by but that. How large one is
/// that its container stretches, that container is laid out for. Answers what
/// was laid out, the innermost first, and none for the board itself.
pub(crate) fn climbs(
    doc: &mut Doc,
    touched: &BTreeSet<NodeId>,
    moved: &mut BTreeSet<NodeId>,
) -> Vec<Option<NodeId>> {
    // By how deep each is. The board is no container, and what is on it is
    // laid out by itself.
    let mut asked: BTreeMap<usize, BTreeSet<NodeId>> = BTreeMap::new();
    let mut is_board = false;
    let before = doc.before();
    let was = before.values().flatten().copied();
    let now = before.keys().copied().chain(touched);
    let now = now.filter_map(|id| doc.get(id));
    for node in was
        .chain(now)
        .filter(|it| it.kind != OutlinedKind::Connector)
    {
        is_board |= node.inside.is_none();
        let lays = node.inside.as_ref().unwrap_or(&node.id);
        // A scene has a rectangle, and nothing in one has.
        let is_flat = doc
            .scene_of(lays)
            .is_none_or(|scene| scene.id == *lays && node.id == *lays);
        if doc.has(lays) && is_flat {
            let deep = doc.above(lays).count();
            asked.entry(deep).or_default().insert(lays.clone());
        }
    }
    let mut laid = Vec::new();
    while let Some((deep, ids)) = asked.pop_last() {
        for id in ids {
            let Some(node) = doc.get(&id) else {
                continue;
            };
            let container = node.inside.clone();
            let size = |placed: &Placed| (placed.w, placed.h);
            let was = node.placed.as_ref().map(size);
            if !is_stretched(doc, node) {
                let mut tree = Tree::of(doc, node);
                tree.lay();
                let at = node.placed.as_ref().map_or((0, 0), |it| (it.x, it.y));
                for (nth, laid) in tree.boxes.iter().enumerate() {
                    // Where it is itself, what is above it says.
                    let (x, y) = if nth == 0 { at } else { laid.at };
                    let placed = Placed {
                        h: laid.height as u64,
                        w: laid.width as u64,
                        x,
                        y,
                    };
                    puts(doc, &laid.id, Some(placed), moved);
                }
                laid.push(Some(id.clone()));
                let now = doc.get(&id).and_then(|it| it.placed.as_ref()).map(size);
                if was == now {
                    continue;
                }
            }
            match container {
                Some(above) => {
                    let above_it = asked.entry(deep.saturating_sub(1)).or_default();
                    above_it.insert(above);
                }
                None => is_board = true,
            }
        }
    }
    if is_board {
        laid.push(None);
    }
    laid
}

/// Lays out again whatever the change of `touched` moves, and answers each
/// node that is somewhere else than it was, or of another size.
pub(crate) fn lay(doc: &mut Doc, touched: &BTreeSet<NodeId>) -> BTreeSet<NodeId> {
    let mut moved = BTreeSet::new();
    if climbs(doc, touched, &mut moved).last() == Some(&None) {
        lays_board(doc, &mut moved);
    }
    connects(doc, touched, &mut moved);
    moved
}

/// Puts everything on the board itself where it is written to be, or beside
/// what it is aligned to.
fn lays_board(doc: &mut Doc, moved: &mut BTreeSet<NodeId>) {
    let board: Vec<Free<'_>> = doc
        .within(None)
        .filter(|node| node.kind != OutlinedKind::Connector)
        .map(|node| {
            let rect = node.value("rect");
            let along = |axis: &str| rect.and_then(|it| it.get(axis)?.as_i64()).unwrap_or(0);
            let size = node.placed.as_ref();
            Free {
                id: &node.id,
                at: (along("x"), along("y")),
                size: size.map_or((1, 1), |it| (it.w as i64, it.h as i64)),
                align: None,
            }
        })
        .collect();
    let aligns: Vec<Option<Align>> = board
        .iter()
        .map(|it| {
            let align = doc.get(it.id)?.value("align_to")?.clone();
            serde_json::from_value(align).ok()
        })
        .collect();
    let board: Vec<Free<'_>> = board
        .into_iter()
        .zip(&aligns)
        .map(|(it, align)| Free {
            align: align.as_ref(),
            ..it
        })
        .collect();
    let places = aligned(&board);
    let places: Vec<(NodeId, (i64, i64))> =
        board.iter().map(|it| it.id.clone()).zip(places).collect();
    for (id, (x, y)) in places {
        let Some(placed) = doc.get(&id).and_then(|it| it.placed.clone()) else {
            continue;
        };
        let placed = Placed {
            x: place(x),
            y: place(y),
            ..placed
        };
        puts(doc, &id, Some(placed), moved);
    }
}

fn puts(doc: &mut Doc, id: &NodeId, placed: Option<Placed>, moved: &mut BTreeSet<NodeId>) {
    if doc.get(id).is_some_and(|node| node.placed != placed) {
        moved.insert(id.clone());
        doc.change(id, |node| node.placed = placed);
    }
}

/// Lays every connector whose ends, or whose own container, may be somewhere
/// else than they were.
fn connects(doc: &mut Doc, touched: &BTreeSet<NodeId>, moved: &mut BTreeSet<NodeId>) {
    let mut asked: BTreeSet<NodeId> = BTreeSet::new();
    let mut next: Vec<NodeId> = touched.iter().chain(moved.iter()).cloned().collect();
    let mut seen: BTreeSet<NodeId> = BTreeSet::new();
    let is_connector = |doc: &Doc, id: &NodeId| {
        doc.get(id)
            .is_some_and(|it| it.kind == OutlinedKind::Connector)
    };
    while let Some(id) = next.pop() {
        if !seen.insert(id.clone()) {
            continue;
        }
        if is_connector(doc, &id) {
            asked.insert(id.clone());
        }
        next.extend(doc.within(Some(&id)).map(|it| it.id.clone()));
        let holders = doc.holders(&id);
        let holders = holders.filter(|it| it.kind == OutlinedKind::Connector);
        next.extend(holders.map(|it| it.id.clone()));
    }
    // One that ends on another comes after it. None comes back to itself, and
    // what was stored so ends where it was begun.
    let mut begun: BTreeSet<NodeId> = BTreeSet::new();
    let mut path: Vec<(NodeId, bool)> = asked.iter().map(|id| (id.clone(), false)).collect();
    while let Some((id, are_placed)) = path.pop() {
        if are_placed {
            let placed = connector(doc, &id);
            puts(doc, &id, placed, moved);
        } else if begun.insert(id.clone()) {
            let ends = connected(doc, &id).into_iter();
            let ends = ends.filter(|it| asked.contains(it) && !begun.contains(it));
            let ends: Vec<_> = ends.map(|it| (it, false)).collect();
            path.push((id, true));
            path.extend(ends);
        }
    }
}

/// Where the corner of what is inside `id` is on the board.
fn corner(doc: &Doc, id: &NodeId) -> (i64, i64) {
    let within = doc.get(id).into_iter().chain(doc.above(id));
    within
        .filter_map(|it| it.placed.as_ref())
        .fold((0, 0), |(x, y), placed| (x + placed.x, y + placed.y))
}

/// Where the end of a connector is on the board: the middle of the side it
/// holds, or of the node. One in a scene is the middle of the scene.
fn end(doc: &Doc, hold: &Hold) -> Option<(i64, i64)> {
    let held = doc.get(&NodeId::parse(&hold.node).ok()?)?;
    let scene = doc.scene_of(&held.id).filter(|it| it.id != held.id);
    let (shown, side) = match scene {
        Some(scene) => (scene, HoldSide::Auto),
        None => (held, hold.side.unwrap_or(HoldSide::Auto)),
    };
    let placed = shown.placed.as_ref()?;
    let (x, y) = corner(doc, &shown.id);
    let (w, h) = (placed.w as i64, placed.h as i64);
    let middle = (x + w.div_euclid(2), y + h.div_euclid(2));
    Some(match side {
        HoldSide::Auto => middle,
        HoldSide::Top => (middle.0, y),
        HoldSide::Bottom => (middle.0, y + h),
        HoldSide::Left => (x, middle.1),
        HoldSide::Right => (x + w, middle.1),
    })
}

/// The least rectangle around the two ends of the connector `id`, in the
/// space of what it is inside.
fn connector(doc: &Doc, id: &NodeId) -> Option<Placed> {
    let node = doc.get(id)?;
    let Some(Kind::Connector(is)) = node.is() else {
        return None;
    };
    let (from, to) = (end(doc, is.from.as_ref()?)?, end(doc, is.to.as_ref()?)?);
    let inside = node.inside.as_ref();
    let (x, y) = inside.map_or((0, 0), |it| corner(doc, it));
    let (left, top) = (from.0.min(to.0), from.1.min(to.1));
    Some(Placed {
        h: side((from.1 - to.1).abs()) as u64,
        w: side((from.0 - to.0).abs()) as u64,
        x: place(left - x),
        y: place(top - y),
    })
}
