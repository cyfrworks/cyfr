// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The faces a modeller tagged. A mesh lists its faces, each with its form,
//! and each of its primitives says which of them its triangles are of, in
//! runs. The tags of a file are whole or they are nothing.

use super::form::as_whole;
use super::json::Json;

const FORMS: [&str; 5] = ["plane", "cyl", "cone", "sphere", "torus"];

fn faces<'a>(mesh: &'a Json<'a>) -> Option<&'a Json<'a>> {
    mesh.get("extras")?.get("sculta_surfaces")
}

fn runs<'a>(primitive: &'a Json<'a>) -> Option<&'a Json<'a>> {
    primitive.get("extras")?.get("sculta_tri_surfaces")
}

fn primitives<'a>(mesh: &'a Json<'a>) -> &'a [Json<'a>] {
    let primitives = mesh.get("primitives").and_then(Json::as_list);
    primitives.unwrap_or_default()
}

/// Whether anything of a mesh is tagged, well or badly.
pub(super) fn is_tagged(mesh: &Json<'_>) -> bool {
    faces(mesh).is_some() || primitives(mesh).iter().any(|it| runs(it).is_some())
}

/// Whether a mesh lists faces of the five forms, and each of its primitives
/// has runs of `[count, code]` that come to exactly the `triangles` it draws.
/// The size of a code is a face's place in the list from 1, its sign is the
/// way the face looks, and 0 is no face.
pub(super) fn are_whole(mesh: &Json<'_>, triangles: &[u64]) -> bool {
    let Some(faces) = faces(mesh).and_then(Json::as_list) else {
        return false;
    };
    // The most faces one mesh lists is the most this holds: 65,535.
    let Ok(count) = u16::try_from(faces.len()) else {
        return false;
    };
    let is_face = |face: &Json<'_>| {
        let form = face.get("k").and_then(Json::as_text);
        form.is_some_and(|form| FORMS.contains(&form))
    };
    let primitives = primitives(mesh);
    faces.iter().all(is_face)
        && primitives.len() == triangles.len()
        && primitives.iter().zip(triangles).all(|(primitive, drawn)| {
            tagged(primitive, count).is_some_and(|tagged| tagged == *drawn)
        })
}

/// How many triangles the runs of a primitive come to, where each run is one
/// of a face among `faces`.
fn tagged(primitive: &Json<'_>, faces: u16) -> Option<u64> {
    let is_code = |code: &Json<'_>| {
        code.as_number()
            .is_some_and(|code| code.fract() == 0.0 && code.abs() <= f64::from(faces))
    };
    runs(primitive)?
        .as_list()?
        .iter()
        .try_fold(0_u64, |sum, run| {
            let [count, code] = run.as_list()? else {
                return None;
            };
            let count = as_whole(count).filter(|count| *count >= 1)?;
            is_code(code).then(|| sum.checked_add(count))?
        })
}
