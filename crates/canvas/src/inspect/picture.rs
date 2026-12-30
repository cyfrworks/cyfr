// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a picture says of itself in its header: which kind it is, how large,
//! and so what it takes once it is decoded. No pixel is.

use prima::Refusal;

use super::bytes::{take, take_u32};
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
    let (media, edges) = if bytes.starts_with(ktx2::IDENTIFIER) {
        return Some(ktx2::read(bytes));
    } else if let Some(rest) = bytes.strip_prefix(b"\x89PNG\r\n\x1a\n") {
        (Media::Png, png(rest))
    } else if let Some(rest) = bytes.strip_prefix(b"\xff\xd8") {
        (Media::Jpeg, jpeg(rest))
    } else {
        let is_webp = take::<4>(bytes.strip_prefix(b"RIFF")?)?
            .1
            .starts_with(b"WEBP");
        is_webp.then(|| (Media::Webp, webp(bytes)))?
    };
    Some(sized(media, edges))
}

fn sized(media: Media, edges: Option<(u32, u32)>) -> Result<Picture, Refusal> {
    let edges = edges.filter(|(width, height)| *width > 0 && *height > 0);
    let (width, height) = edges.ok_or(PICTURE)?;
    EDGE.holds(width.max(height).into())?;
    // Four bytes a pixel, and a third more for its smaller copies. Both
    // edges are within the bound, so neither product is near what a number
    // holds.
    let pixels = u64::from(width).saturating_mul(height.into());
    Ok(Picture {
        media,
        edges: (width, height),
        bytes: pixels.saturating_mul(16).div_ceil(3),
        is_srgb: true,
    })
}

/// What the first chunk says, which is `IHDR`, of 13 bytes.
fn png(rest: &[u8]) -> Option<(u32, u32)> {
    let rest = rest.strip_prefix(b"\0\0\0\x0dIHDR")?;
    let (width, rest) = take(rest)?;
    let (height, rest) = take(rest)?;
    // Its depth, colour, compression, filter, interlace and checksum.
    take::<9>(rest)?;
    Some((u32::from_be_bytes(width), u32::from_be_bytes(height)))
}

/// What the header of the first frame says. The segments before it are
/// stepped over by their lengths.
fn jpeg(mut rest: &[u8]) -> Option<(u32, u32)> {
    loop {
        rest = rest.strip_prefix(b"\xff")?;
        // Any number of the same may come before a marker.
        let marker = loop {
            let ([byte], after) = take(rest)?;
            rest = after;
            if byte != 0xff {
                break byte;
            }
        };
        let (length, _) = take(rest)?;
        let (segment, after) = rest.split_at_checked(u16::from_be_bytes(length).into())?;
        let segment = segment.get(2..)?;
        match marker {
            // Tables of codes and an extension, which are among the frames'.
            0xc4 | 0xc8 | 0xcc => {}
            0xc0..=0xcf => {
                let (_, sizes) = take::<1>(segment)?;
                let (height, sizes) = take(sizes)?;
                let (width, _) = take(sizes)?;
                let edge = |bytes| u32::from(u16::from_be_bytes(bytes));
                return Some((edge(width), edge(height)));
            }
            // A stuffed byte, a restart, another start or end, or pixels
            // before any frame said how large it is.
            0x00 | 0x01 | 0xd0..=0xda => return None,
            _ => {}
        }
        rest = after;
    }
}

/// What the first chunk says, by which of the three it is.
fn webp(bytes: &[u8]) -> Option<(u32, u32)> {
    let (size, rest) = take_u32(bytes.strip_prefix(b"RIFF")?)?;
    let body = rest.get(..usize::try_from(size).ok()?)?;
    let (name, body) = take::<4>(body.strip_prefix(b"WEBP")?)?;
    let (size, body) = take_u32(body)?;
    let chunk = body.get(..usize::try_from(size).ok()?)?;
    // Two of the three write an edge as one less than it is.
    let more = |edge: u32| edge.saturating_add(1);
    match &name {
        b"VP8 " => {
            let ([tag, _, _], rest) = take(chunk)?;
            let (width, rest) = take(rest.strip_prefix(b"\x9d\x01\x2a")?)?;
            let (height, _) = take(rest)?;
            // The two bits above each are how it is to be scaled.
            let edge = |bytes| u32::from(u16::from_le_bytes(bytes) & 0x3fff);
            (tag & 1 == 0).then(|| (edge(width), edge(height)))
        }
        b"VP8L" => {
            let (bits, _) = take_u32(chunk.strip_prefix(b"\x2f")?)?;
            Some((more(bits & 0x3fff), more(bits >> 14 & 0x3fff)))
        }
        b"VP8X" => {
            let (_, rest) = take::<4>(chunk)?;
            let ([a, b, c], rest) = take(rest)?;
            let ([d, e, f], _) = take(rest)?;
            let edge = |low, middle, high| more(u32::from_le_bytes([low, middle, high, 0]));
            Some((edge(a, b, c), edge(d, e, f)))
        }
        _ => None,
    }
}
