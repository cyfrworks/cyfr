// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What says of a node that it is still the one somebody saw: a control's
//! `face`, a recipe's `source`, a shape's `geometry`. Each is of a JSON of its
//! own in its one canonical form, so whatever is not in that is no part of it.

use prima::digest::Digest;
use prima::json;
use serde_json::{Value as Json, json};

use crate::ops::canvas::OutlinedKind;
use crate::scene::doc::{By, Doc, Mark, Node};
use crate::scene::kinds;

/// Of `value`, which holds no number a language here would write otherwise.
pub(crate) fn of(value: &Json) -> Digest {
    let text = value.to_string();
    let read = json::read(text.as_bytes()).ok();
    let whole = read.and_then(|value| Digest::of_json(&value).ok());
    whole.unwrap_or_else(|| Digest::of(text.as_bytes()))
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
    let shape = kinds::members(node.props(), made_of);
    Some(of(&json!({ kinds::word(node.kind): shape })))
}

/// What a person is shown of a control before they use it, and what it asks.
/// Its value now is no part of it.
pub(crate) fn face(doc: &Doc, node: &Node) -> Option<Digest> {
    let made_of = kinds::made_of(node.kind);
    if made_of.is_empty() {
        return None;
    }
    let mut face = kinds::members(node.props(), made_of);
    face.insert("node".to_owned(), node.id.as_str().into());
    face.insert("made".to_owned(), node.made.into());
    face.insert("kind".to_owned(), kinds::word(node.kind).into());
    if let Some((model, param)) = moved(doc, node) {
        let param = kinds::shown_of(param);
        face.insert(
            "moves".to_owned(),
            json!({ "node": model.id.as_str(), "made": model.made, "param": param }),
        );
    }
    Some(of(&Json::Object(face)))
}

/// Who wrote anything last of what the face of the control `node` is of. Whoever
/// moved the parameter it moves is not among them.
pub(crate) fn drawn_by(doc: &Doc, node: &Node) -> By {
    let made_of = kinds::made_of(node.kind);
    let marks = node.bag.held().marks.iter();
    let marks = marks.filter(|(what, _)| made_of.contains(&kinds::list_of(what)));
    let own = marks.map(|(_, mark)| (mark.at, mark.by));
    let param = moved(doc, node).and_then(|(model, param)| {
        let key = kinds::key_of("params", param)?;
        model.mark(&format!("params.{key}"))
    });
    let all = own.chain(param.map(Mark::shaped));
    let last = all.max_by_key(|(at, _)| *at);
    last.map_or(node.by, |(_, by)| by)
}

/// The model a control moves a parameter of, and that parameter as it stands.
pub(crate) fn moved<'d>(doc: &'d Doc, node: &Node) -> Option<(&'d Node, &'d Json)> {
    let moves = node.value("moves")?;
    let holding = kinds::holding("moves", moves)?;
    let model = doc.get(&prima::canvas::NodeId::parse(holding.node).ok()?)?;
    let param = model.value(&format!("params.{}", holding.param?))?;
    Some((model, param))
}
