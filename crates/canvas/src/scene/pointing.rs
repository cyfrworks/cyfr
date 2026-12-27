// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How much of what somebody picked out still holds. Everything it goes by is
//! kept with the nodes themselves, so it answers the same however little of
//! the past is kept. Wherever evidence is missing, the answer is the lesser
//! one, and nobody is ever given a place that nobody picked.

use prima::canvas::{Pick as Picked, Pointing, SurfaceForm as Form, Vector as At};
use prima::digest::Digest;
use prima::{Refusal, Revision};

use crate::ops::canvas::{
    CanvasReadPointedFirst as First, Direction, OutlinedKind, Pick, Point, Still, Surface,
    SurfaceForm, Vector,
};
use crate::scene::digests;
use crate::scene::doc::{Asset, Doc, Node};
use crate::scene::refusals as no;
use crate::scene::view;

/// What a pointing comes to now.
pub(crate) struct Pointed<'d> {
    pub(crate) first: First,
    pub(crate) still: Still,
    /// The first node as it stands, unless it is gone.
    pub(crate) node: Option<&'d Node>,
}

pub(crate) fn resolve<'d>(doc: &'d Doc, pointing: &Pointing) -> Result<Pointed<'d>, Refusal> {
    let Revision(seen) = pointing.revision;
    if seen > doc.revision {
        return Err(no::REVISION_UNKNOWN);
    }
    // The one that was picked, and none that has its id since.
    let still = |id| doc.get(id).filter(|node| node.made <= seen);
    let node = pointing.nodes.first().and_then(still);
    let nodes = pointing.nodes.iter().filter(|it| still(it).is_some());
    let mut holds = Still {
        nodes: nodes.map(ToString::to_string).collect(),
        pick: None,
        row: None,
        spot: pointing.spot.map(|it| Point { x: it.x, y: it.y }),
    };
    let Some(node) = node else {
        // Nothing was picked out, so nothing of it is another.
        let first = if pointing.nodes.is_empty() {
            First::Same
        } else {
            First::Gone
        };
        return Ok(Pointed {
            first,
            still: holds,
            node: None,
        });
    };
    let row = pointing.row.as_ref();
    let row = row.filter(|row| {
        let what = format!("rows.{row}");
        node.value(&what).is_some() && node.mark(&what).is_some_and(|it| it.made <= seen)
    });
    holds.row = row.map(ToString::to_string);
    let shape = Shape::of(doc, node);
    let last = doc.above(&node.id).map(|it| it.changed);
    let is_same = last.chain([node.changed]).all(|at| at <= seen);
    let pick = pointing.pick.as_deref();
    let (first, pick) = if is_same {
        (
            First::Same,
            pick.map(|pick| shape.whole(doc, node, pick, true)),
        )
    } else if shape.is_still(pick) {
        (
            First::Changed,
            pick.map(|pick| shape.whole(doc, node, pick, false)),
        )
    } else {
        (
            First::Remade,
            pick.and_then(|pick| shape.part_of(doc, pick)),
        )
    };
    holds.pick = pick;
    Ok(Pointed {
        first,
        still: holds,
        node: Some(node),
    })
}

/// Every asset whose names say what of `pointing` still holds: the one that
/// was on the screen, and the one that is now.
pub(crate) fn asks_names(doc: &Doc, pointing: &Pointing) -> Vec<String> {
    let picked = pointing.pick.as_ref().and_then(|it| it.asset);
    let picked = doc.assets.values().filter(|it| Some(it.blob) == picked);
    let first = pointing.nodes.first().and_then(|id| doc.get(id));
    let shown = first.and_then(|it| it.text("asset")).map(str::to_owned);
    picked.map(|it| it.id.clone()).chain(shown).collect()
}

/// What shape a node is now, by what names it.
struct Shape<'d> {
    /// Of a model: the file it shows.
    asset: Option<&'d Asset>,
    /// Of a `solid` or `voxels`.
    geometry: Option<Digest>,
    /// Whether it is a thing that has one.
    has_one: bool,
}

impl<'d> Shape<'d> {
    fn of(doc: &'d Doc, node: &Node) -> Self {
        let asset = node
            .text("asset")
            .filter(|_| node.kind == OutlinedKind::Model);
        let geometry = digests::geometry(node);
        Self {
            asset: asset.and_then(|it| doc.assets.get(it)),
            has_one: geometry.is_some() || node.kind == OutlinedKind::Model,
            geometry,
        }
    }

    /// Whether it is the very shape that was picked, as the pick says.
    fn is_still(&self, pick: Option<&Picked>) -> bool {
        if !self.has_one {
            // There is none to be another.
            return true;
        }
        let Some(pick) = pick else {
            return false;
        };
        let same = |picked: Option<Digest>, now: Option<Digest>| picked.is_some() && picked == now;
        same(pick.asset, self.asset.map(|it| it.blob)) || same(pick.geometry, self.geometry)
    }

    /// The whole of `pick`, of a shape that is what it was. Its place in the
    /// scene is worked out anew where the node may be somewhere else, and only
    /// from a place on the node.
    fn whole(&self, doc: &Doc, node: &Node, pick: &Picked, is_same: bool) -> Pick {
        let part = pick.node_index.map(u64::from);
        let part = part.filter(|at| self.asset.is_some_and(|it| it.parts.has(*at)));
        let point = pick.point.as_ref().map(vector);
        let world = if is_same {
            pick.world.as_ref().map(vector)
        } else {
            point.as_ref().map(|at| view::in_scene(doc, node, at))
        };
        let tagged = self
            .asset
            .and_then(|it| it.model.as_ref())
            .is_some_and(|it| it.surfaces);
        let surface = pick.surface.filter(|_| tagged && part.is_some());
        Pick {
            asset: self.asset.map(|it| it.blob.to_string()),
            geometry: self.geometry.map(|it| it.to_string()),
            node_index: part,
            normal: pick.normal.map(|it| Direction {
                x: it.x,
                y: it.y,
                z: it.z,
            }),
            // As the file has it, whatever the pick says it is called.
            part_name: part.and_then(|at| Some(self.asset?.names().part(at)?.to_owned())),
            point,
            surface: surface.map(|it| Surface {
                form: form(it.form),
                index: it.index.get().into(),
            }),
            world,
        }
    }

    /// The part of the file that is shown now which has the name of the one
    /// that was picked, if that name is one part's alone in both. Never a
    /// face, and never a place.
    fn part_of(&self, doc: &Doc, pick: &Picked) -> Option<Pick> {
        let old = pick.asset?;
        // It may have been let go of, and then nothing says what it had.
        let old = doc.assets.values().find(|it| it.blob == old)?;
        let name = old.names().part(pick.node_index?.into())?;
        old.names().only().get(name)?;
        let new = self.asset?;
        let part = *new.names().only().get(name)?;
        Some(Pick {
            asset: Some(new.blob.to_string()),
            geometry: None,
            node_index: Some(part),
            normal: None,
            part_name: Some(name.to_owned()),
            point: None,
            surface: None,
            world: None,
        })
    }
}

fn vector(at: &At) -> Vector {
    Vector {
        x: at.x,
        y: at.y,
        z: at.z,
    }
}

const fn form(form: Form) -> SurfaceForm {
    match form {
        Form::Plane => SurfaceForm::Plane,
        Form::Cylinder => SurfaceForm::Cylinder,
        Form::Cone => SurfaceForm::Cone,
        Form::Sphere => SurfaceForm::Sphere,
        Form::Torus => SurfaceForm::Torus,
    }
}
