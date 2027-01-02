// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a picture says of itself in its header: which kind it is, how large,
//! and so what it takes once it is decoded. No pixel is.

use prima::Refusal;
use prima::picture::{self, Kind};

use super::refuse::{EDGE, PICTURE};
use super::{ktx2, ops::canvas::Media};

pub(super) struct Picture {
    pub(super) media: Media,
    /// In pixels, and neither edge is none.
    pub(super) edges: (u32, u32),
    /// What it takes once it is decoded.
    pub(super) bytes: u64,
    /// Whether its colours are as sRGB has them, as all are but a texture's
    /// that says otherwise.
    pub(super) is_srgb: bool,
}

/// Reads the header `bytes` begin with, or answers none where they begin as
/// no picture does.
pub(super) fn read(bytes: &[u8]) -> Option<Result<Picture, Refusal>> {
    if bytes.starts_with(ktx2::IDENTIFIER) {
        return Some(ktx2::read(bytes));
    }
    Some(picture::read(bytes)?.map_err(|_| PICTURE).and_then(sized))
}

fn sized(read: picture::Picture) -> Result<Picture, Refusal> {
    let (width, height) = (read.width, read.height);
    EDGE.holds(width.max(height).into())?;
    // Four bytes a pixel, and a third more for its smaller copies. Both
    // edges are within the bound, so neither product is near what a number
    // holds.
    let pixels = u64::from(width).saturating_mul(height.into());
    Ok(Picture {
        media: match read.kind {
            Kind::Png => Media::Png,
            Kind::Jpeg => Media::Jpeg,
            Kind::Webp => Media::Webp,
        },
        edges: (width, height),
        bytes: pixels.saturating_mul(16).div_ceil(3),
        is_srgb: true,
    })
}
