// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `canvas.asset`: one piece of a model or a picture. Each piece asks three
//! things in one snapshot: the caller's session, their live right to this
//! thread, and whether this thread's canvas holds these bytes now. A hash is
//! a name, and gives nobody a right to what it names.

use std::sync::{Arc, Mutex, PoisonError};

use arca::{BlobRef, PIECE_BYTES, ScopedRead as _, Value};
use prima::digest::Digest;
use prima::{Class, Reason, Refusal, b64};
use sanctum::{Admitted, CameBy};

use crate::Parts;
use crate::open::{NOT_FOUND, look};
use crate::ops::{CanvasAsset, CanvasAssetAnswer};
use crate::scene::refusals;
use crate::tables::{ASSET_OF, AssetRow};

/// How many pieces are read at once: for one session or one connection of a
/// device, and for everyone.
const FOR_ONE: usize = 4;
const FOR_ALL: usize = 32;

const TOO_MANY: Refusal = Refusal::new(
    Class::RateLimited,
    Reason::new("too_many_pieces"),
    "Too many pieces are being read at once. Ask again once one has come.",
);
const NO_PIECE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("asset_piece_unknown"),
    "A piece begins at a multiple of 131,072 below the asset's size.",
);

/// Whoever is being given a piece now.
#[derive(Default)]
pub(crate) struct Line(Mutex<Vec<CameBy>>);

/// A place in the line, for as long as it is kept.
struct Placed<'l> {
    line: &'l Line,
    of: CameBy,
}

impl Line {
    fn enter(&self, of: CameBy) -> Result<Placed<'_>, Refusal> {
        let mut held = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        let own = held.iter().filter(|it| **it == of).count();
        if own >= FOR_ONE || held.len() >= FOR_ALL {
            return Err(TOO_MANY);
        }
        held.push(of.clone());
        Ok(Placed { line: self, of })
    }
}

impl Drop for Placed<'_> {
    fn drop(&mut self) {
        let mut held = self.line.0.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(at) = held.iter().position(|it| *it == self.of) {
            held.swap_remove(at);
        }
    }
}

pub(crate) async fn piece(
    parts: &Arc<Parts>,
    call: Admitted<CanvasAsset>,
) -> Result<CanvasAssetAnswer, Refusal> {
    let _placed = parts.line.enter(call.came_by().ok_or(NOT_FOUND)?)?;
    let args = call.args();
    let digest = Digest::parse(&args.blob).map_err(|_| refusals::DIGEST)?;
    let from = args.from.unwrap_or(0);
    let piece = PIECE_BYTES as u64;
    let index = u32::try_from(from / piece).map_err(|_| NO_PIECE)?;
    if !from.is_multiple_of(piece) {
        return Err(NO_PIECE);
    }
    let threads = parts.threads.clone();
    let found = parts.store().read(move |tx| {
        let thread = call.args().thread;
        let rows = look(&call, tx, &*threads, thread)?;
        let (thread, digest) = (thread.to_string(), digest.to_string());
        let of = [
            ("thread", Value::Text(&thread)),
            ("digest", Value::Text(&digest)),
        ];
        let row: Option<AssetRow> = rows.one(ASSET_OF, of)?;
        Ok::<_, Refusal>(row.map(|row| (row.asset, rows.scope())))
    });
    let (asset, scope) = found.await?.ok_or(NOT_FOUND)?;
    if from >= asset.size {
        return Err(NO_PIECE);
    }
    let blob = BlobRef {
        scope,
        digest,
        size: asset.size,
    };
    let bytes = parts.blobs.piece(&blob, index).await;
    // It may have been let go of between the two, and is not there then.
    let bytes = bytes.map_err(|why| match why.class {
        Class::NotFound => NOT_FOUND,
        _ => why,
    })?;
    let next = from + bytes.len() as u64;
    Ok(CanvasAssetAnswer::Piece {
        base64: b64::encode(&bytes),
        media: asset.media,
        next: (next < asset.size).then_some(next),
        size: asset.size,
    })
}
