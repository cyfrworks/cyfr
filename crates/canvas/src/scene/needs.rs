// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a node of each kind needs, and what goes together in one. The wire
//! leaves every property out as a change does, so a node is held to this as
//! the batch leaves it.

use std::collections::BTreeSet;

use prima::Refusal;
use prima::canvas::NodeId;
use prima::op::Bounded as _;
use serde_json::Value as Json;

use crate::ops::canvas::{
    Form, FormFieldsItemAsks, Hold, Kind, ModelParamsItem, OutlinedKind, SolidForm,
};
use crate::scene::doc::{Doc, Node};
use crate::scene::refusals as no;
use crate::scene::{batch, kinds};

fn needs(all: bool) -> Result<(), Refusal> {
    if all { Ok(()) } else { Err(no::INCOMPLETE) }
}

fn agrees(all: bool) -> Result<(), Refusal> {
    if all { Ok(()) } else { Err(no::INCONSISTENT) }
}

fn some<T>(list: Option<&Vec<T>>) -> bool {
    list.is_some_and(|it| !it.is_empty())
}

/// A figure and how far it goes, if it says.
struct Range {
    value: Option<i64>,
    least: Option<i64>,
    most: Option<i64>,
    step: Option<i64>,
}

impl Range {
    fn holds(&self) -> Result<(), Refusal> {
        let ordered = self
            .least
            .zip(self.most)
            .is_none_or(|(least, most)| least < most);
        let within = self.value.is_none_or(|value| {
            self.least.is_none_or(|least| least <= value)
                && self.most.is_none_or(|most| value <= most)
        });
        agrees(ordered && within && self.step.is_none_or(|step| step >= 1))
    }
}

impl From<&ModelParamsItem> for Range {
    fn from(param: &ModelParamsItem) -> Self {
        Self {
            value: param.value,
            least: param.least,
            most: param.most,
            step: param.step,
        }
    }
}

fn form(form: &Form) -> Result<(), Refusal> {
    needs(some(form.fields.as_ref()) && form.send.is_some())?;
    for field in form.fields.iter().flatten() {
        let picks = matches!(
            field.asks,
            Some(FormFieldsItemAsks::One | FormFieldsItemAsks::Many)
        );
        needs(field.label.is_some() && field.asks.is_some())?;
        needs(!picks || some(field.choices.as_ref()))?;
        agrees(picks || field.choices.is_none())?;
    }
    Ok(())
}

/// Holds `node` to what its kind needs, and to what goes together in it.
pub(crate) fn hold(doc: &Doc, node: &Node) -> Result<(), Refusal> {
    let is = node.is().ok_or(no::INCONSISTENT)?;
    // What each operation gave was in its bounds, and what they come to
    // together may not be.
    is.check().map_err(|_| no::ENTRIES)?;
    let in_scene = doc.is_in_scene(&node.id);
    let has_rect = node.value("rect").is_some() || node.value("align_to").is_some();
    if has_rect && (in_scene || node.kind == OutlinedKind::Connector) {
        return Err(no::NO_RECTANGLE);
    }
    match &is {
        Kind::Card(it) => needs(it.title.is_some() || it.shows.is_some()),
        Kind::Table(it) => {
            needs(some(it.columns.as_ref()))?;
            let mut columns = it.columns.iter().flatten();
            let sorts = it.sort_by.as_ref();
            agrees(sorts.is_none_or(|by| columns.any(|column| column.key == *by)))
        }
        Kind::Form(it) => form(it),
        Kind::Chart(it) => {
            needs(it.drawn_as.is_some() && some(it.series.as_ref()))?;
            needs(it.series.iter().flatten().all(|one| one.values.is_some()))
        }
        Kind::Inspector(it) => needs(it.of.is_some()),
        Kind::Slider(it) => {
            let own = [it.value, it.least, it.most, it.step];
            let has_own = own.iter().any(Option::is_some);
            let shows_own = it.decimals.is_some() || it.unit.is_some();
            needs(it.label.is_some())?;
            needs(it.moves.is_some() || it.least.is_some() && it.most.is_some())?;
            agrees(it.moves.is_none() || !(has_own || shows_own))?;
            let [value, least, most, step] = own;
            let range = Range {
                value,
                least,
                most,
                step,
            };
            range.holds()
        }
        Kind::Toggle(it) => {
            needs(it.label.is_some())?;
            agrees(it.moves.is_none() || it.is_on.is_none())
        }
        Kind::Button(it) => needs(it.label.is_some()),
        Kind::Markdown(it) => needs(it.text.is_some()),
        Kind::Group(it) => agrees(if in_scene {
            it.layout.is_none()
        } else {
            it.pose.is_none()
        }),
        Kind::Shape(it) => needs(it.form.is_some()),
        Kind::Note(it) => needs(it.text.is_some()),
        Kind::Connector(it) => needs(it.from.is_some() && it.to.is_some()),
        Kind::Stroke(it) => {
            needs(some(it.points.as_ref()))?;
            agrees(it.points.as_ref().is_some_and(|it| it.len() % 2 == 0))
        }
        Kind::Image(it) => needs(it.asset.is_some() && it.says.is_some()),
        Kind::Annotation(it) => needs(it.about.is_some() && it.text.is_some()),
        Kind::Scene(_) => Ok(()),
        Kind::Solid(it) => {
            needs(it.form.is_some())?;
            let size = it.size.as_ref().ok_or(no::INCOMPLETE)?;
            let is_flat = it.form == Some(SolidForm::Plane);
            agrees(size.x > 0 && size.z > 0 && (size.y > 0 || is_flat && size.y == 0))
        }
        Kind::Voxels(it) => {
            needs(it.edge.is_some() && some(it.blocks.as_ref()))?;
            let blocks: BTreeSet<_> = it.blocks.iter().flatten().map(|it| &it.key).collect();
            let mut named = it.fills.iter().flatten().filter_map(|it| it.block.as_ref());
            agrees(named.all(|block| blocks.contains(block)))
        }
        Kind::Model(it) => {
            needs(it.asset.is_some() || it.recipe.is_some())?;
            for param in it.params.iter().flatten() {
                needs(param.value.is_some())?;
                Range::from(param).holds()?;
            }
            Ok(())
        }
        Kind::Light(it) => needs(it.form.is_some()),
        Kind::Camera(it) => needs(it.eye.is_some() && it.looks_at.is_some()),
        Kind::Measure(it) => {
            let has_point =
                |hold: &Option<Hold>| hold.as_ref().is_some_and(|it| it.point.is_some());
            needs(has_point(&it.from) && has_point(&it.to))
        }
    }
}

/// A property that names what is not there, or what it may not.
pub(crate) struct Misnamed {
    pub(crate) node: NodeId,
    pub(crate) what: String,
    /// The node it names, if it names one.
    pub(crate) held: Option<NodeId>,
    why: Refusal,
}

/// Holds every node the batch touched, and every one that holds on to one of
/// those, to naming what there is and what it may.
pub(crate) fn hold_names(doc: &Doc, touched: &BTreeSet<NodeId>) -> Result<(), Refusal> {
    let first = misnamed(doc, touched).into_iter().next();
    first.map_or(Ok(()), |it| Err(it.why))
}

/// Every property of those that does not.
pub(crate) fn misnamed(doc: &Doc, touched: &BTreeSet<NodeId>) -> Vec<Misnamed> {
    let mut asked: BTreeSet<&NodeId> = BTreeSet::new();
    for id in touched {
        let within = doc.below(id).into_iter().map(|node| &node.id);
        for id in within.chain([id]) {
            asked.insert(id);
            asked.extend(doc.holders(id).map(|node| &node.id));
        }
    }
    let mut misnamed = Vec::new();
    for node in asked.into_iter().filter_map(|id| doc.get(id)) {
        for (what, value) in kinds::each(node.props()) {
            if let Err(why) = names(doc, node, &what, value) {
                let held = kinds::holding(&what, value);
                misnamed.push(Misnamed {
                    node: node.id.clone(),
                    held: held.and_then(|it| NodeId::parse(it.node).ok()),
                    what,
                    why,
                });
            }
        }
    }
    misnamed
}

/// Holds `what` of `node` to naming what there is and what it may.
fn names(doc: &Doc, node: &Node, what: &str, value: &Json) -> Result<(), Refusal> {
    names_what_there_is(doc, node, what, value)?;
    let Some(holding) = kinds::holding(what, value) else {
        return Ok(());
    };
    let held = NodeId::parse(holding.node).ok();
    let held = held.and_then(|id| doc.get(&id)).ok_or(no::NAMES_NOTHING)?;
    let scene = doc.scene_of(&node.id).map(|it| &it.id);
    let there = doc.scene_of(&held.id).map(|it| &it.id);
    let is_new = |what: &str| node.mark(what).is_some_and(|it| it.at > doc.revision);
    match (node.kind, what) {
        // A length is between two places of one space, and a scene opens at a
        // camera of its own.
        (OutlinedKind::Measure, _) if there != scene => Err(no::INCONSISTENT),
        (_, "opens_at") if there != Some(&node.id) => Err(no::INCONSISTENT),
        // Two that were moved apart since are each where they are.
        (_, "align_to") if held.inside != node.inside && is_new("align_to") => Err(no::APART),
        _ => Ok(()),
    }
}

/// The assets, the part and the parameter that `what` names are there, and
/// each asset is of a kind that `node` shows.
fn names_what_there_is(doc: &Doc, node: &Node, what: &str, value: &Json) -> Result<(), Refusal> {
    for asset in kinds::assets(what, value) {
        let asset = doc.assets.get(asset).ok_or(no::NAMES_NOTHING)?;
        if !batch::shows(node.kind, what != "asset", asset.media) {
            return Err(no::NOT_ITS_KIND);
        }
    }
    let holding = kinds::holding(what, value);
    let held = holding.and_then(|it| doc.get(&NodeId::parse(it.node).ok()?));
    let (Some(holding), Some(held)) = (holding, held) else {
        return Ok(());
    };
    let param = holding.param.map(|it| format!("params.{it}"));
    let asset = held.text("asset").and_then(|it| doc.assets.get(it));
    let has_param = param.is_none_or(|it| held.value(&it).is_some());
    let has_part = holding
        .part
        .is_none_or(|part| asset.is_some_and(|it| it.part(part).is_some()));
    if has_param && has_part {
        Ok(())
    } else {
        Err(no::NAMES_NOTHING)
    }
}
