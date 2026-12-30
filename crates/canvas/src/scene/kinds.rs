// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The closed catalog of kinds: what each holds, what a new one needs, how it
//! is made, and which of its properties name something else on the canvas.

use serde::de::value::{MapAccessDeserializer, MapDeserializer};
use serde_json::{Map, Value as Json};

use crate::ops::canvas::{Kind, Media, OutlinedKind};

/// What a node of any kind has beside what its kind has.
pub(crate) const COMMON: [&str; 5] = ["align_to", "hidden", "locked", "name", "rect"];
/// Those of them a writer may take out again. What is hidden or locked is
/// shown and unlocked instead.
const LETS_GO: [&str; 3] = ["align_to", "name", "rect"];

/// The lists whose entries merge by what each goes by. `parts` go by their
/// place in the file, and the rest by `key`.
const KEYED: [&str; 7] = [
    "blocks", "columns", "fields", "params", "parts", "rows", "series",
];

pub(crate) fn is_keyed(list: &str) -> bool {
    KEYED.contains(&list)
}

/// The place in its file of the part that goes by `key`. That is written one
/// way, `3` and never `03` or `+3`: what somebody did to a part is marked, held
/// against what is newer, and undone by that very text.
fn part(key: &str) -> Option<u64> {
    let place: u64 = key.parse().ok()?;
    (place.to_string() == key).then_some(place)
}

/// Whether `what`, where it is one of a model's parts, is written as one.
pub(crate) fn is_spelled(what: &str) -> bool {
    what.strip_prefix("parts.")
        .is_none_or(|key| part(key).is_some())
}

/// What an entry of `list` goes by.
pub(crate) fn key_of(list: &str, entry: &Json) -> Option<String> {
    if list == "parts" {
        return entry.get("node_index")?.as_u64().map(|at| at.to_string());
    }
    entry.get("key")?.as_str().map(str::to_owned)
}

/// Where in `entries`, which are of `list`, the one is that goes by `key`.
pub(crate) fn place_of(list: &str, entries: &[Json], key: &str) -> Option<usize> {
    if list == "parts" {
        let index = part(key)?;
        let is_it = |entry: &Json| entry.get("node_index").and_then(Json::as_u64) == Some(index);
        return entries.iter().position(is_it);
    }
    let is_it = |entry: &Json| entry.get("key").and_then(Json::as_str) == Some(key);
    entries.iter().position(is_it)
}

use OutlinedKind::{
    Annotation, Button, Camera, Card, Chart, Connector, Form, Group, Image, Inspector, Light,
    Markdown, Measure, Model, Note, Scene, Shape, Slider, Solid, Stroke, Table, Toggle, Voxels,
};

pub(crate) const KINDS: [OutlinedKind; 23] = [
    Card, Table, Form, Chart, Inspector, Slider, Toggle, Button, Markdown, Group, Shape, Note,
    Connector, Stroke, Image, Annotation, Scene, Solid, Voxels, Model, Light, Camera, Measure,
];

/// A kind's own word, as the wire has it.
pub(crate) const fn word(kind: OutlinedKind) -> &'static str {
    match kind {
        Card => "card",
        Table => "table",
        Form => "form",
        Chart => "chart",
        Inspector => "inspector",
        Slider => "slider",
        Toggle => "toggle",
        Button => "button",
        Markdown => "markdown",
        Group => "group",
        Shape => "shape",
        Note => "note",
        Connector => "connector",
        Stroke => "stroke",
        Image => "image",
        Annotation => "annotation",
        Scene => "scene",
        Solid => "solid",
        Voxels => "voxels",
        Model => "model",
        Light => "light",
        Camera => "camera",
        Measure => "measure",
    }
}

pub(crate) fn of_word(word: &str) -> Option<OutlinedKind> {
    KINDS.into_iter().find(|kind| self::word(*kind) == word)
}

/// The properties of a kind's own.
pub(crate) const fn properties(kind: OutlinedKind) -> &'static [&'static str] {
    match kind {
        Card => &["title", "text", "tone", "shows", "layout"],
        Table => &["columns", "rows", "sort_by", "falling"],
        Form => &["title", "fields", "send"],
        Chart => &["title", "drawn_as", "along", "series", "decimals", "unit"],
        Inspector => &["of", "shows"],
        Slider => &[
            "label", "moves", "value", "least", "most", "step", "decimals", "unit", "tells",
        ],
        Toggle => &["label", "moves", "is_on", "tells"],
        Button => &["label", "tone"],
        Markdown => &["text"],
        Group => &["title", "fill", "layout", "pose"],
        Shape => &["form", "text", "fill", "line", "width", "dashed"],
        Note => &["text", "fill"],
        Connector => &[
            "from", "to", "form", "heads", "label", "line", "width", "dashed",
        ],
        Stroke => &["points", "pen", "line", "width"],
        Image => &["asset", "says", "fit"],
        Annotation => &["about", "text", "tone", "resolved"],
        Scene => &["ground", "sky", "unit", "opens_at"],
        Solid => &["form", "size", "pose", "material", "again"],
        Voxels => &["pose", "edge", "blocks", "fills"],
        Model => &[
            "pose",
            "asset",
            "made_from",
            "recipe",
            "params",
            "parts",
            "plays",
            "face",
            "watches_you",
        ],
        Light => &["form", "color", "strength", "pose", "cone"],
        Camera => &["eye", "looks_at", "field"],
        Measure => &["from", "to", "along"],
    }
}

/// Whether a node of `kind` may be without `what`: one of its properties, or
/// an entry of one of its keyed lists.
pub(crate) fn may_be_without(kind: OutlinedKind, what: &str) -> bool {
    match what.split_once('.') {
        Some((list, key)) => is_keyed(list) && properties(kind).contains(&list) && !key.is_empty(),
        None => LETS_GO.contains(&what) || properties(kind).contains(&what),
    }
}

/// Whether people act on it.
pub(crate) const fn is_control(kind: OutlinedKind) -> bool {
    matches!(kind, Button | Form | Slider | Toggle)
}

/// What a control is made of: the properties a person is shown of it before
/// they use it, and what it asks. Its value now is none of them. Nothing of a
/// kind that is no control.
pub(crate) const fn made_of(kind: OutlinedKind) -> &'static [&'static str] {
    match kind {
        Button => &["label", "tone"],
        Toggle => &["label", "moves", "tells"],
        Slider => &[
            "label", "moves", "least", "most", "step", "decimals", "unit", "tells",
        ],
        Form => &["title", "fields", "send"],
        _ => &[],
    }
}

/// What a person is shown of the parameter `param` on a control that moves it,
/// but for where it stands.
pub(crate) fn shown_of(param: &Json) -> Map<String, Json> {
    let shown = ["key", "label", "least", "most", "step", "decimals", "unit"];
    param
        .as_object()
        .map_or_else(Map::new, |it| members(it, &shown))
}

/// The members `names` of `held` that it has.
pub(crate) fn members(held: &Map<String, Json>, names: &[&str]) -> Map<String, Json> {
    let there = names.iter().filter_map(|name| {
        let value = held.get(*name)?;
        Some(((*name).to_owned(), value.clone()))
    });
    there.collect()
}

/// Whether anything can be inside it.
pub(crate) const fn is_container(kind: OutlinedKind) -> bool {
    matches!(kind, Card | Group | Scene)
}

/// Whether one of `kind` is among those a scene holds, or a group in one.
pub(crate) const fn is_of_scenes(kind: OutlinedKind) -> bool {
    matches!(
        kind,
        Annotation | Camera | Group | Light | Measure | Model | Solid | Voxels
    )
}

/// Whether one of `kind` is among those the board holds, or what is on it.
pub(crate) const fn is_of_boards(kind: OutlinedKind) -> bool {
    !matches!(kind, Camera | Light | Measure | Model | Solid | Voxels)
}

/// Whether none of `kind` ever has a rectangle: a connector goes where its
/// ends are, and a thing of a scene has a pose.
pub(crate) const fn has_no_rect(kind: OutlinedKind) -> bool {
    matches!(kind, Connector) || !is_of_boards(kind)
}

/// Whether one of `kind` may show an asset of `media`, as the picture of a
/// material or as what it is itself.
pub(crate) const fn shows(kind: OutlinedKind, is_texture: bool, media: Media) -> bool {
    match (kind, media) {
        (Model, Media::Glb | Media::Vrm) => !is_texture,
        (_, Media::Glb | Media::Vrm) | (Image, Media::Ktx2) => false,
        (Model, _) => is_texture,
        _ => true,
    }
}

/// How wide and high one is made where nobody wrote it and its content does
/// not say.
pub(crate) const fn made(kind: OutlinedKind) -> (i64, i64) {
    match kind {
        Card | Inspector => (320, 0),
        Table | Chart => (480, 320),
        Form => (360, 0),
        Slider => (320, 64),
        Toggle => (240, 40),
        Button => (160, 40),
        Markdown => (480, 0),
        Shape => (160, 96),
        Note => (200, 200),
        Annotation => (240, 0),
        Scene => (640, 400),
        Group => (160, 96),
        Connector | Stroke | Image => (0, 0),
        // Nothing in a scene has a rectangle.
        Solid | Voxels | Model | Light | Camera | Measure => (0, 0),
    }
}

/// `own` as the type the catalog has for `kind`.
pub(crate) fn typed<'a>(
    kind: OutlinedKind,
    own: impl Iterator<Item = (&'a str, &'a Json)>,
) -> Option<Kind> {
    let own = MapDeserializer::<_, serde_json::Error>::new(own);
    let whole = std::iter::once((word(kind), MapAccessDeserializer::new(own)));
    let whole = MapDeserializer::<_, serde_json::Error>::new(whole);
    Kind::deserialize(MapAccessDeserializer::new(whole)).ok()
}

/// A kind as it came, as its word and its properties.
pub(crate) fn untyped(kind: &Kind) -> Option<(OutlinedKind, Map<String, Json>)> {
    let Json::Object(whole) = serde_json::to_value(kind).ok()? else {
        return None;
    };
    let (word, own) = whole.into_iter().next()?;
    match own {
        Json::Object(own) => Some((of_word(&word)?, own)),
        _ => None,
    }
}

/// Every property by the name its mark has, each entry of a keyed list by its
/// own.
pub(crate) fn each(props: &Map<String, Json>) -> impl Iterator<Item = (String, &Json)> {
    props.iter().flat_map(|(name, value)| {
        let entries = value.as_array().filter(|_| is_keyed(name));
        let alone = entries.is_none().then(|| (name.clone(), value));
        let entries = entries.into_iter().flatten();
        let entries = entries
            .filter_map(move |entry| Some((format!("{name}.{}", key_of(name, entry)?), entry)));
        alone.into_iter().chain(entries)
    })
}

/// What a property is to the node it names, which says what becomes of it
/// when that goes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Grip {
    /// It is nothing without it: a connector, an annotation, a measure, an
    /// inspector or a control is removed with what it holds.
    Firm,
    /// It is cleared: a row's `about`, an `align_to`, a scene's `opens_at`.
    Loose,
}

/// One node that a property names.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Holding<'a> {
    pub(crate) node: &'a str,
    /// The part of its model, by its place in the file.
    pub(crate) part: Option<u64>,
    /// The parameter of it, for a control that moves one.
    pub(crate) param: Option<&'a str>,
    pub(crate) grip: Grip,
}

/// What the property `what` holds on to, if it names a node: one of a node's
/// own, or an entry of one of its lists.
pub(crate) fn holding<'a>(what: &str, value: &'a Json) -> Option<Holding<'a>> {
    let hold = |hold: &'a Json, grip| {
        Some(Holding {
            node: hold.get("node")?.as_str()?,
            part: hold.get("node_index").and_then(Json::as_u64),
            param: hold.get("param").and_then(Json::as_str),
            grip,
        })
    };
    let named = |node: &'a str, grip| Holding {
        node,
        part: None,
        param: None,
        grip,
    };
    match list_of(what) {
        "from" | "to" | "about" | "moves" => hold(value, Grip::Firm),
        "of" => value.as_str().map(|node| named(node, Grip::Firm)),
        "align_to" => hold(value, Grip::Loose),
        "opens_at" => value.as_str().map(|node| named(node, Grip::Loose)),
        "rows" => hold(value.get("about")?, Grip::Loose),
        _ => None,
    }
}

/// The property `what` is, or the list it is an entry of.
pub(crate) fn list_of(what: &str) -> &str {
    what.split_once('.').map_or(what, |(list, _)| list)
}

/// The property or the entry `what` of `props`: `text`, `rows.r7`, `parts.3`.
pub(crate) fn value<'p>(props: &'p Map<String, Json>, what: &str) -> Option<&'p Json> {
    let Some((list, key)) = what.split_once('.') else {
        return props.get(what);
    };
    let entries = props.get(list)?.as_array()?;
    entries.get(place_of(list, entries, key)?)
}

/// Every value of `props` on its own, with the list it is of or its own name.
pub(crate) fn values(props: &Map<String, Json>) -> impl Iterator<Item = (&str, &Json)> {
    props.iter().flat_map(|(name, value)| {
        let entries = value.as_array().filter(|_| is_keyed(name));
        let alone = entries.is_none().then_some(value);
        let all = alone.into_iter().chain(entries.into_iter().flatten());
        all.map(move |value| (name.as_str(), value))
    })
}

/// The value `what` without the node it held, and none where it was nothing
/// else.
pub(crate) fn let_go(what: &str, value: &Json) -> Option<Json> {
    if list_of(what) != "rows" {
        return None;
    }
    let mut row = value.clone();
    row.as_object_mut()?.remove("about");
    Some(row)
}

/// The assets the property `what` names.
pub(crate) fn assets<'a>(what: &str, value: &'a Json) -> Vec<&'a str> {
    let named = match what {
        "asset" => value.as_str(),
        _ => pictured(what, value).map(|(asset, _)| asset),
    };
    named.into_iter().collect()
}

/// The picture that the material in the property `what` is drawn with, and
/// whether it is read blocky: as the material says, and else as a block's is
/// and nothing else's.
pub(crate) fn pictured<'a>(what: &str, value: &'a Json) -> Option<(&'a str, bool)> {
    let (material, otherwise) = match list_of(what) {
        "material" => (Some(value), false),
        "blocks" => (value.get("material"), true),
        "parts" => (value.get("material"), false),
        _ => return None,
    };
    let material = material?;
    let is_blocky = material.get("blocky").and_then(Json::as_bool);
    Some((
        material.get("texture")?.as_str()?,
        is_blocky.unwrap_or(otherwise),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ops::CanvasApply;
    use prima::Operation as _;
    use serde_json::json;

    /// The lists above are the catalog's own: each kind, each of its
    /// properties, and each list whose entries have a key.
    #[test]
    fn every_kind_has_the_properties_the_catalog_gives_it() {
        let schema: Json = serde_json::from_str(CanvasApply::DECL.args_schema.unwrap()).unwrap();
        let text = schema.to_string();
        let find = |word: &str| -> Json {
            // A kind is an object of one member, which is its word.
            let mut stack = vec![&schema];
            while let Some(at) = stack.pop() {
                if at["required"] == json!([word])
                    && at["properties"][word]["type"] == "object"
                    && at["properties"].as_object().unwrap().len() == 1
                {
                    return at["properties"][word].clone();
                }
                match at {
                    Json::Object(held) => stack.extend(held.values()),
                    Json::Array(held) => stack.extend(held),
                    _ => {}
                }
            }
            panic!("{word} is not in {}", &text[..200])
        };
        let mut keyed = std::collections::BTreeSet::new();
        for kind in KINDS {
            assert_eq!(of_word(word(kind)), Some(kind));
            let declared = find(word(kind));
            let declared = declared["properties"].as_object().unwrap();
            let mut own = properties(kind).to_vec();
            own.sort_unstable();
            assert_eq!(own, declared.keys().collect::<Vec<_>>(), "{}", word(kind));
            for (name, value) in declared {
                let by = if name == "parts" { "node_index" } else { "key" };
                if value["items"]["properties"].get(by).is_some() {
                    keyed.insert(name.clone());
                }
            }
        }
        assert_eq!(keyed.into_iter().collect::<Vec<_>>(), KEYED);
    }

    /// A control is made of all it has but the value it stands at.
    #[test]
    fn a_control_is_made_of_all_but_its_value() {
        for kind in KINDS {
            assert_eq!(is_control(kind), !made_of(kind).is_empty(), "{kind:?}");
            if is_control(kind) {
                let mut other = properties(kind).to_vec();
                other.retain(|it| !["value", "is_on"].contains(it));
                assert_eq!(made_of(kind), other, "{kind:?}");
            }
        }
    }

    #[test]
    fn a_picture_is_read_as_its_material_says_and_blocky_on_a_block() {
        let of = |more: Json| {
            let mut material = json!({ "texture": "wood" });
            material
                .as_object_mut()
                .unwrap()
                .extend(more.as_object().unwrap().clone());
            material
        };
        for (more, smooth, block) in [
            (json!({}), false, true),
            (json!({ "blocky": true }), true, true),
            (json!({ "blocky": false }), false, false),
        ] {
            let material = of(more);
            let within = json!({ "material": material });
            let read = |what, value| pictured(what, value).unwrap();
            assert_eq!(read("material", &material), ("wood", smooth));
            assert_eq!(read("parts.3", &within), ("wood", smooth));
            assert_eq!(read("blocks.a", &within), ("wood", block));
        }
        assert_eq!(pictured("blocks.a", &json!({ "key": "a" })), None);
        assert_eq!(pictured("asset", &json!("wood")), None);
    }

    #[test]
    fn a_part_is_written_one_way() {
        let parts = [json!({ "node_index": 3 }), json!({ "node_index": 30 })];
        for (key, at) in [("3", Some(0)), ("30", Some(1)), ("4", None)] {
            assert_eq!(place_of("parts", &parts, key), at, "{key}");
        }
        for key in ["03", "+3", "3 ", "3.0", "-3", "", "lid"] {
            assert_eq!(place_of("parts", &parts, key), None, "{key}");
            assert!(!is_spelled(&format!("parts.{key}")), "{key}");
        }
        for what in ["parts.0", "parts.3", "parts", "rows.03", "name"] {
            assert!(is_spelled(what), "{what}");
        }
    }

    #[test]
    fn what_a_node_may_be_without_is_a_property_of_its_kind() {
        for (kind, what, may) in [
            (Table, "rows.r7", true),
            (Table, "rows", true),
            (Table, "text", false),
            (Table, "rows.", false),
            (Card, "rows.r7", false),
            (Card, "layout", true),
            (Card, "layout.gap", false),
            (Card, "name", true),
            (Card, "locked", false),
            (Card, "hidden", false),
            (Model, "parts.3", true),
        ] {
            assert_eq!(may_be_without(kind, what), may, "{what}");
        }
    }
}
