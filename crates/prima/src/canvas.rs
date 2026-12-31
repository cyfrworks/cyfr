// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person picked out on a canvas, as it travels with their words. A
//! message carries it, Aqua reads it and Canvas resolves it.
//!
//! It is read here and held to its bounds, and nothing more. Whether a node
//! is still there, and how much of a pick still holds, is Canvas's to say.
//! Every number is an integer: board units on the board, micrometres in a
//! scene, and millionths for a direction.

use std::fmt;
use std::num::NonZeroU16;

use serde::{Deserialize, Deserializer, Serialize, Serializer};

use crate::digest::Digest;
use crate::id::Revision;
use crate::json::MAX_SAFE_INTEGER;
use crate::op::{Bounded, OutOfBounds, check_integer, check_len, present};
use crate::{name_only, object_only};

/// How many nodes a person picks out at once.
pub const MAX_NODES: usize = 32;
/// How far from the middle of the board a place is, in board units.
pub const MAX_BOARD: i64 = 1_000_000;
/// How far from the middle of a scene one is, in micrometres: 10 km.
pub const MAX_LENGTH: i64 = 10_000_000_000;
/// How long a direction is, in millionths, and so the most it is along one
/// axis.
pub const DIRECTION: i64 = 1_000_000;
/// How far from that a direction of whole millionths may be. Each axis is off
/// by less than one, whichever way whoever wrote it rounds, and the whole by
/// less than the diagonal of a cube of one.
pub const DIRECTION_ROUNDING: i64 = 2;
/// The last of the nodes a file of a model has.
pub const MAX_NODE_INDEX: u32 = 4_095;

const MAX_ID_BYTES: usize = 64;
const MAX_PART_NAME_CHARS: usize = 128;

/// Text that is none of a canvas's names.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct InvalidName(pub &'static str);

impl fmt::Display for InvalidName {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "not a {}", self.0)
    }
}

impl std::error::Error for InvalidName {}

/// Whether `text` is 1 to 64 of `a-z0-9_-`.
fn is_word(text: &str) -> bool {
    let is_letter = |byte: u8| {
        byte.is_ascii_lowercase() || byte.is_ascii_digit() || matches!(byte, b'_' | b'-')
    };
    (1..=MAX_ID_BYTES).contains(&text.len()) && text.bytes().all(is_letter)
}

macro_rules! names {
    ($($(#[$doc:meta])* $name:ident, $what:literal, $is_one:expr;)+) => {$(
        $(#[$doc])*
        #[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
        pub struct $name(String);

        impl $name {
            pub fn parse(text: &str) -> Result<Self, InvalidName> {
                let is_one: fn(&str) -> bool = $is_one;
                is_one(text)
                    .then(|| Self(text.to_owned()))
                    .ok_or(InvalidName($what))
            }

            pub fn as_str(&self) -> &str {
                &self.0
            }
        }

        impl fmt::Display for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str(&self.0)
            }
        }

        impl Serialize for $name {
            fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
                serializer.serialize_str(&self.0)
            }
        }

        impl<'de> Deserialize<'de> for $name {
            fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
                let text = String::deserialize(deserializer)?;
                Self::parse(&text).map_err(serde::de::Error::custom)
            }
        }
    )+};
}

names! {
    /// What its writer calls a node: 1 to 64 of `a-z0-9_-`.
    NodeId, "node", is_word;
    /// What an entry of a keyed list goes by, spelled as a node's id is.
    Key, "key", is_word;
    /// What a file calls one of its parts, as the file has it: 1 to 128
    /// characters, whichever they are. A person and a model read it, and
    /// nothing is found by it.
    PartName, "part's name", |text| {
        (1..=MAX_PART_NAME_CHARS).contains(&text.chars().count())
    };
}

/// A place on the board, in board units.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(remote = "Self", deny_unknown_fields)]
pub struct Point {
    pub x: i64,
    pub y: i64,
}

/// A place in a scene or in a node's own space, in micrometres.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(remote = "Self", deny_unknown_fields)]
pub struct Vector {
    pub x: i64,
    pub y: i64,
    pub z: i64,
}

/// Which way something looks: one unit long, each axis in whole millionths
/// of it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(remote = "Self", deny_unknown_fields)]
pub struct Direction {
    pub x: i64,
    pub y: i64,
    pub z: i64,
}

/// The form of a tagged face.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(remote = "Self", rename_all = "snake_case")]
pub enum SurfaceForm {
    Plane,
    Cylinder,
    Cone,
    Sphere,
    Torus,
}

/// A tagged face of a part.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(remote = "Self", deny_unknown_fields)]
pub struct Surface {
    /// Its place among the part's faces, from 1.
    pub index: NonZeroU16,
    pub form: SurfaceForm,
}

/// A place on a node in a scene, and the shape it was picked on.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(remote = "Self", deny_unknown_fields)]
pub struct Pick {
    /// Of a model: its asset's bytes.
    #[serde(
        default,
        deserialize_with = "present",
        skip_serializing_if = "Option::is_none"
    )]
    pub asset: Option<Digest>,
    /// Of a `solid` or `voxels`: what its shape was.
    #[serde(
        default,
        deserialize_with = "present",
        skip_serializing_if = "Option::is_none"
    )]
    pub geometry: Option<Digest>,
    /// The part, by its place among the file's nodes.
    #[serde(
        default,
        deserialize_with = "present",
        skip_serializing_if = "Option::is_none"
    )]
    pub node_index: Option<u32>,
    #[serde(
        default,
        deserialize_with = "present",
        skip_serializing_if = "Option::is_none"
    )]
    pub part_name: Option<PartName>,
    #[serde(
        default,
        deserialize_with = "present",
        skip_serializing_if = "Option::is_none"
    )]
    pub surface: Option<Surface>,
    /// Where a ray met it, in the scene's space. None unless one did.
    #[serde(
        default,
        deserialize_with = "present",
        skip_serializing_if = "Option::is_none"
    )]
    pub world: Option<Vector>,
    /// The same place, in the node's own space.
    #[serde(
        default,
        deserialize_with = "present",
        skip_serializing_if = "Option::is_none"
    )]
    pub point: Option<Vector>,
    /// Which way the face looks there, in the node's own space.
    #[serde(
        default,
        deserialize_with = "present",
        skip_serializing_if = "Option::is_none"
    )]
    pub normal: Option<Direction>,
}

/// What a person picked out on a canvas.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(remote = "Self", deny_unknown_fields)]
pub struct Pointing {
    /// The canvas's revision on the screen.
    pub revision: Revision,
    /// The one last picked first.
    pub nodes: Vec<NodeId>,
    /// A place on the board.
    #[serde(
        default,
        deserialize_with = "present",
        skip_serializing_if = "Option::is_none"
    )]
    pub spot: Option<Point>,
    /// A row of the first node, when it is a table.
    #[serde(
        default,
        deserialize_with = "present",
        skip_serializing_if = "Option::is_none"
    )]
    pub row: Option<Key>,
    /// A place on the first node, when it is in a scene. It is several times
    /// the rest, and most messages point at none.
    #[serde(
        default,
        deserialize_with = "present",
        skip_serializing_if = "Option::is_none"
    )]
    pub pick: Option<Box<Pick>>,
}

object_only!(Point, Vector, Direction, Surface, Pick, Pointing);
name_only!(SurfaceForm);

/// Holds each axis to `most` on either side of the middle.
fn check_axes(axes: &[(&'static str, i64)], most: i64) -> Result<(), OutOfBounds> {
    axes.iter().try_for_each(|(axis, value)| {
        check_integer(axis, (*value).into(), (-most).into(), most.into())
    })
}

impl Bounded for Point {
    fn check(&self) -> Result<(), OutOfBounds> {
        check_axes(&[("x", self.x), ("y", self.y)], MAX_BOARD)
    }
}

impl Bounded for Vector {
    fn check(&self) -> Result<(), OutOfBounds> {
        check_axes(&[("x", self.x), ("y", self.y), ("z", self.z)], MAX_LENGTH)
    }
}

impl Bounded for Direction {
    fn check(&self) -> Result<(), OutOfBounds> {
        let axes = [("x", self.x), ("y", self.y), ("z", self.z)];
        check_axes(&axes, DIRECTION)?;
        // No axis is past a million here, so the squares are far from the
        // most a number holds.
        let long = axes.iter().map(|(_, along)| along * along).sum::<i64>();
        let (least, most) = (
            DIRECTION - DIRECTION_ROUNDING,
            DIRECTION + DIRECTION_ROUNDING,
        );
        check_integer(
            "normal",
            long.into(),
            (least * least).into(),
            (most * most).into(),
        )
    }
}

impl Bounded for Pick {
    fn check(&self) -> Result<(), OutOfBounds> {
        if let Some(at) = self.node_index {
            check_integer("node_index", at.into(), 0, MAX_NODE_INDEX.into())?;
        }
        self.world.iter().try_for_each(Bounded::check)?;
        self.point.iter().try_for_each(Bounded::check)?;
        self.normal.iter().try_for_each(Bounded::check)
    }
}

impl Bounded for Pointing {
    fn check(&self) -> Result<(), OutOfBounds> {
        let Revision(revision) = self.revision;
        check_integer("revision", revision.into(), 0, MAX_SAFE_INTEGER.into())?;
        check_len("nodes", self.nodes.len(), 0, MAX_NODES)?;
        self.spot.iter().try_for_each(Bounded::check)?;
        self.pick.iter().try_for_each(|pick| pick.check())
    }
}

#[cfg(test)]
mod tests {
    use serde_json::{Value, json};

    use super::*;
    use crate::op::{self, Misread};

    const ASSET: &str = "sha256:9f2c1b7e0d4a6385c9e1f0a7b3d25846e7c8091a2b3c4d5e6f708192a3b4c5d6";

    /// A face of a part of a model.
    fn a_face() -> Value {
        json!({
            "revision": 57,
            "nodes": ["bracket"],
            "pick": {
                "asset": ASSET,
                "node_index": 3, "part_name": "plate",
                "surface": { "index": 4, "form": "cylinder" },
                "world": { "x": 217_500, "y": 804_000, "z": -12_000 },
                "point": { "x": 17_500, "y": 4_000, "z": -12_000 },
                "normal": { "x": 0, "y": 0, "z": 1_000_000 }
            }
        })
    }

    fn read(value: &Value) -> Result<Pointing, Misread> {
        op::read(&value.to_string())
    }

    /// `a_face` with `value` at `at`, or without what is there.
    fn with(at: &str, value: impl Into<Option<Value>>) -> Value {
        let mut whole = a_face();
        let (within, name) = at.rsplit_once('/').unwrap();
        let held = whole.pointer_mut(within).unwrap().as_object_mut().unwrap();
        match value.into() {
            Some(value) => held.insert(name.to_owned(), value),
            None => held.remove(name),
        };
        whole
    }

    fn past(field: &str, refused: Result<Pointing, Misread>) {
        match refused {
            Err(Misread::OutOfBounds(why)) => assert_eq!(why.field, field),
            other => panic!("{field}: {other:?}"),
        }
    }

    #[test]
    fn what_was_picked_is_read_and_written_the_same() {
        let place = json!({ "revision": 0, "nodes": [], "spot": { "x": -1_000_000, "y": 40 } });
        let row = json!({ "revision": 9, "nodes": ["prices", "note-1"], "row": "r_7" });
        let shape = json!({
            "revision": 2, "nodes": ["hut"],
            "pick": { "geometry": ASSET, "world": { "x": 10_000_000_000_i64, "y": 0, "z": 0 } }
        });
        for whole in [a_face(), place, row, shape] {
            let pointing = read(&whole).unwrap();
            assert_eq!(serde_json::to_value(&pointing).unwrap(), whole);
        }
        let face = read(&a_face()).unwrap();
        assert_eq!(face.revision, Revision(57));
        assert_eq!(face.nodes[0].as_str(), "bracket");
        let pick = face.pick.unwrap();
        assert_eq!(pick.asset.unwrap().to_string(), ASSET);
        assert_eq!(pick.surface.unwrap().form, SurfaceForm::Cylinder);
        assert_eq!(pick.part_name.unwrap().to_string(), "plate");
        assert_eq!((pick.geometry, face.spot, face.row), (None, None, None));
    }

    #[test]
    fn a_name_is_spelled_one_way() {
        for word in ["a", "hut", "bracket_r4", "note-1", "7", &"z".repeat(64)] {
            assert_eq!(NodeId::parse(word).unwrap().as_str(), word);
            assert_eq!(Key::parse(word).unwrap().to_string(), word);
        }
        for word in ["", "Hut", "a b", "rows.r7", "é", "a/b", &"z".repeat(65)] {
            assert_eq!(NodeId::parse(word), Err(InvalidName("node")), "{word}");
            assert_eq!(Key::parse(word), Err(InvalidName("key")), "{word}");
        }
        // A part's name is whatever the file calls it, up to a length.
        for name in ["Plate 1", "é\n", "bracket", &"é".repeat(128)] {
            assert_eq!(PartName::parse(name).unwrap().as_str(), name);
        }
        for name in ["", &"é".repeat(129)] {
            assert!(PartName::parse(name).is_err());
        }
        assert_eq!(InvalidName("node").to_string(), "not a node");
    }

    #[test]
    fn every_number_and_list_is_held_to_its_bound() {
        for (at, most, field) in [
            ("/pick/world/x", MAX_LENGTH, "x"),
            ("/pick/world/z", MAX_LENGTH, "z"),
            ("/pick/point/y", MAX_LENGTH, "y"),
        ] {
            for sign in [1, -1] {
                assert!(read(&with(at, json!(sign * most))).is_ok(), "{at}");
                past(field, read(&with(at, json!(sign * (most + 1)))));
            }
        }
        for sign in [1, -1] {
            let spot = |x: i64| with("/spot", json!({ "x": x, "y": 0 }));
            assert!(read(&spot(sign * MAX_BOARD)).is_ok());
            past("x", read(&spot(sign * (MAX_BOARD + 1))));
        }
        assert!(read(&with("/pick/node_index", json!(4_095))).is_ok());
        past("node_index", read(&with("/pick/node_index", json!(4_096))));
        assert!(read(&with("/revision", json!(MAX_SAFE_INTEGER))).is_ok());
        let later = json!(MAX_SAFE_INTEGER + 1);
        past("revision", read(&with("/revision", later)));
        assert!(read(&with("/nodes", json!(vec!["a"; 32]))).is_ok());
        past("nodes", read(&with("/nodes", json!(vec!["a"; 33]))));
    }

    #[test]
    fn a_normal_is_one_unit_long() {
        let normal =
            |[x, y, z]: [i64; 3]| read(&with("/pick/normal", json!({ "x": x, "y": y, "z": z })));
        for one in [
            [1_000_000, 0, 0],
            [0, -1_000_000, 0],
            // Between two axes and between three, rounded and cut.
            [707_107, 707_107, 0],
            [707_106, 707_106, 0],
            [577_350, -577_350, 577_350],
            [577_351, 577_351, 577_351],
            // At what rounding may leave of it, and no further.
            [999_998, 0, 0],
            [1_000_000, 2_000, 0],
        ] {
            assert!(normal(one).is_ok(), "{one:?}");
        }
        for none in [
            [0, 0, 0],
            [1, 0, 0],
            [999_997, 0, 0],
            [500_000, 500_000, 500_000],
            [1_000_000, 1_000_000, 0],
            [1_000_000, 2_001, 0],
            [-1_000_000, 1_000_000, -1_000_000],
        ] {
            past("normal", normal(none));
        }
        for sign in [1, -1] {
            past("z", normal([0, 0, sign * 1_000_001]));
        }
        // Any direction, rounded to whole millionths either way.
        for step in 0..1_000 {
            let (turn, lift) = (f64::from(step) * 0.618, f64::from(step) * 0.003 - 1.5);
            let whole = [turn.cos() * lift.cos(), turn.sin() * lift.cos(), lift.sin()];
            for by in [f64::round, f64::trunc, f64::floor, f64::ceil] {
                let axes = whole.map(|along| by(along * 1e6) as i64);
                assert!(normal(axes).is_ok(), "{axes:?}");
            }
        }
    }

    #[test]
    fn what_has_another_shape_is_no_pointing() {
        for (at, value) in [
            ("/revision", None),
            ("/nodes", None),
            ("/seen", Some(json!(1))),
            ("/pick/triangle", Some(json!(1))),
            ("/revision", Some(json!(-1))),
            ("/revision", Some(json!(57.0))),
            ("/nodes", Some(json!("bracket"))),
            ("/nodes", Some(json!(["Bracket"]))),
            // A member that is there says something.
            ("/spot", Some(Value::Null)),
            ("/row", Some(Value::Null)),
            ("/pick", Some(Value::Null)),
            ("/pick/asset", Some(Value::Null)),
            ("/row", Some(json!("rows.r7"))),
            ("/spot", Some(json!([1, 2]))),
            ("/spot", Some(json!({ "x": 1 }))),
            ("/pick/asset", Some(json!(&ASSET[7..]))),
            ("/pick/geometry", Some(json!(ASSET.to_uppercase()))),
            ("/pick/node_index", Some(json!(-1))),
            ("/pick/part_name", Some(json!(""))),
            // The faces are counted from 1, and are of five forms.
            ("/pick/surface/index", Some(json!(0))),
            ("/pick/surface/index", Some(json!(65_536))),
            ("/pick/surface/form", Some(json!("wedge"))),
            ("/pick/surface/form", None),
            ("/pick/world/z", None),
            ("/pick/world/w", Some(json!(0))),
            ("/pick/normal/x", Some(json!(0.5))),
        ] {
            let member = at.split('/').nth(1).unwrap().to_owned();
            let why = match (at, &value) {
                ("/seen", _) => Misread::Malformed,
                ("/revision" | "/nodes", None) => Misread::Missing(member),
                _ => Misread::Unreadable(member),
            };
            assert_eq!(read(&with(at, value.clone())), Err(why), "{at} {value:?}");
        }
    }
}
