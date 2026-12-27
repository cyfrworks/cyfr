// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What says of a node that it is still the one somebody saw: a control's
//! `face`, a recipe's `source`, a shape's `geometry`. Each is of a JSON of its
//! own in its one canonical form, so whatever is not in that is no part of it.

use prima::digest::Digest;
use prima::json;
use serde_json::{Map, Value as Json, json};

use crate::ops::canvas::OutlinedKind;
use crate::scene::doc::{Doc, Node};
use crate::scene::kinds;

/// Of `value`, which holds no number a language here would write otherwise.
pub(crate) fn of(value: &Json) -> Digest {
    let text = value.to_string();
    let read = json::read(text.as_bytes()).ok();
    let whole = read.and_then(|value| Digest::of_json(&value).ok());
    whole.unwrap_or_else(|| Digest::of(text.as_bytes()))
}

/// The members `names` of `held` that it has.
fn members(held: &Map<String, Json>, names: &[&str]) -> Map<String, Json> {
    let there = names.iter().filter_map(|name| {
        let value = held.get(*name)?;
        Some(((*name).to_owned(), value.clone()))
    });
    there.collect()
}

/// What a result of the model `node` is made from: its generator, its script
/// and every figure that reads, by their keys. None without a recipe. What a
/// parameter is called and how far it goes is no part of it.
pub(crate) fn source(node: &Node) -> Option<Digest> {
    let recipe = node.props().get("recipe")?;
    let params = node.props().get("params").and_then(Json::as_array);
    let mut params: Vec<&Json> = params.into_iter().flatten().collect();
    params.sort_by_key(|param| kinds::key_of("params", param));
    let or =
        |param: &Json, name: &str, otherwise: Json| param.get(name).cloned().unwrap_or(otherwise);
    let params: Vec<Json> = params
        .into_iter()
        .map(|param| {
            json!({
                "key": param["key"],
                "value": param["value"],
                "decimals": or(param, "decimals", 0.into()),
                "unit": or(param, "unit", "none".into()),
            })
        })
        .collect();
    Some(of(&json!({
        "made_with": recipe["made_with"],
        "source": recipe["source"],
        "params": params,
    })))
}

/// Which shape a `solid` or `voxels` is, whatever it looks like and wherever
/// it is.
pub(crate) fn geometry(node: &Node) -> Option<Digest> {
    let made_of: &[&str] = match node.kind {
        OutlinedKind::Solid => &["form", "size", "again"],
        OutlinedKind::Voxels => &["edge", "fills"],
        _ => return None,
    };
    let shape = members(node.props(), made_of);
    Some(of(&json!({ kinds::word(node.kind): shape })))
}

/// What a person is shown of a control before they use it, and what it asks.
/// Its value now is no part of it.
pub(crate) fn face(doc: &Doc, node: &Node) -> Option<Digest> {
    let shown: &[&str] = match node.kind {
        OutlinedKind::Button => &["label", "tone"],
        OutlinedKind::Toggle => &["label", "tells"],
        OutlinedKind::Slider => &[
            "label", "least", "most", "step", "decimals", "unit", "tells",
        ],
        OutlinedKind::Form => &["title", "fields", "send"],
        _ => return None,
    };
    let mut face = members(node.props(), shown);
    face.insert("node".to_owned(), node.id.as_str().into());
    face.insert("made".to_owned(), node.made.into());
    face.insert("kind".to_owned(), kinds::word(node.kind).into());
    if let Some((model, param)) = moved(doc, node) {
        let shown = ["key", "label", "least", "most", "step", "decimals", "unit"];
        let param = param.as_object().map(|it| members(it, &shown));
        face.insert(
            "moves".to_owned(),
            json!({ "node": model.id.as_str(), "made": model.made, "param": param }),
        );
    }
    Some(of(&Json::Object(face)))
}

/// The model a control moves a parameter of, and that parameter as it stands.
pub(crate) fn moved<'d>(doc: &'d Doc, node: &Node) -> Option<(&'d Node, &'d Json)> {
    let moves = node.value("moves")?;
    let holding = kinds::holding("moves", moves)?;
    let model = doc.get(&prima::canvas::NodeId::parse(holding.node).ok()?)?;
    let param = model.value(&format!("params.{}", holding.param?))?;
    Some((model, param))
}
