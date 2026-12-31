// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A KTX2 texture's header: a flat picture of block-compressed levels, in
//! one of three encodings, each held to its own rule. No block is unpacked,
//! and what a level comes to is worked out from the texture's edges alone.

use prima::Refusal;

use super::bytes::{stretch, take, take_u32, take_u64};
use super::ops::canvas::Media;
use super::picture::Picture;
use super::refuse::{
    EDGE, EDGES, ENCODING, FLAT, LEVEL_SIZE, LEVELS, SWAPPED, TEXTURE, TURNED, total,
};

pub(super) const IDENTIFIER: &[u8] = b"\xabKTX 20\xbb\r\n\x1a\n";

const MAX_LEVELS: u32 = 13;
/// The most a block of 4 by 4 pixels takes in any compressed format a
/// graphics card has, which is also what one of UASTC is.
const BLOCK_BYTES: u64 = 16;
/// The colour models of the two, as a data format descriptor names them.
const ETC1S: u8 = 163;
const UASTC: u8 = 166;
/// The transfer function of sRGB, as one names it.
const SRGB: u8 = 2;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Encoding {
    Etc1s,
    Uastc,
    UastcZstd,
}

pub(super) fn read(bytes: &[u8]) -> Result<Picture, Refusal> {
    let whole =
        |offset: u32, length: u32| stretch(bytes, offset.into(), length.into()).ok_or(TEXTURE);
    let header = Header::read(bytes).ok_or(TEXTURE)?;
    let [width, height] = header.edges;
    if (header.depth, header.layers, header.faces) != (0, 0, 1) {
        return Err(FLAT);
    }
    if [width, height]
        .iter()
        .any(|edge| *edge == 0 || edge % 4 != 0)
    {
        return Err(EDGES);
    }
    let longer = width.max(height);
    EDGE.holds(longer.into())?;
    // Each level halves the longer edge, down to one of a pixel.
    let possible = longer.ilog2().saturating_add(1).min(MAX_LEVELS);
    if header.levels == 0 || header.levels > possible {
        return Err(LEVELS);
    }

    let [described, noted] = header.stretches;
    let described = Described::read(whole(described.0, described.1)?).ok_or(TEXTURE)?;
    notes(whole(noted.0, noted.1)?)?;
    let (offset, length) = header.shared;
    let encoding = match (header.format, header.scheme, described.model) {
        (0, 1, ETC1S) => {
            // What every level is unpacked with.
            let shared = stretch(bytes, offset, length);
            shared.filter(|it| !it.is_empty()).ok_or(TEXTURE)?;
            Encoding::Etc1s
        }
        (0, 0, UASTC) => Encoding::Uastc,
        (0, 2, UASTC) => Encoding::UastcZstd,
        _ => return Err(ENCODING),
    };
    // A block of UASTC is one sample, whether or not it has alpha.
    if described.has_two && encoding != Encoding::Etc1s {
        return Err(TEXTURE);
    }

    let mut rest = header.rest;
    let mut taken = 0_u64;
    for level in 0..header.levels {
        let (it, after) = Level::take(rest).ok_or(TEXTURE)?;
        rest = after;
        stretch(bytes, it.offset, it.length).ok_or(TEXTURE)?;
        let blocks = |edge: u32| u64::from((edge >> level).max(1).div_ceil(4));
        let plain = [blocks(width), blocks(height), BLOCK_BYTES]
            .into_iter()
            .fold(1, u64::saturating_mul);
        let is_right = match encoding {
            Encoding::Etc1s => it.unpacked == 0,
            Encoding::Uastc => it.unpacked == plain && it.length == plain,
            Encoding::UastcZstd => it.unpacked == plain,
        };
        if !is_right {
            return Err(LEVEL_SIZE);
        }
        taken = total([taken, plain]);
    }
    Ok(Picture {
        media: Media::Ktx2,
        edges: (width, height),
        bytes: taken,
        is_srgb: described.transfer == SRGB,
    })
}

struct Header<'a> {
    format: u32,
    edges: [u32; 2],
    depth: u32,
    layers: u32,
    faces: u32,
    levels: u32,
    scheme: u32,
    /// Where the descriptor of its format is and how long, and its notes.
    stretches: [(u32, u32); 2],
    /// Where what all of its levels share is, and how long.
    shared: (u64, u64),
    /// What comes after it, which is where its levels are.
    rest: &'a [u8],
}

impl<'a> Header<'a> {
    fn read(bytes: &'a [u8]) -> Option<Self> {
        let rest = bytes.strip_prefix(IDENTIFIER)?;
        let (format, rest) = take_u32(rest)?;
        // The size of what its bytes are swapped by, which they never are.
        let (_, rest) = take_u32(rest)?;
        let (width, rest) = take_u32(rest)?;
        let (height, rest) = take_u32(rest)?;
        let (depth, rest) = take_u32(rest)?;
        let (layers, rest) = take_u32(rest)?;
        let (faces, rest) = take_u32(rest)?;
        let (levels, rest) = take_u32(rest)?;
        let (scheme, rest) = take_u32(rest)?;
        let (described_at, rest) = take_u32(rest)?;
        let (described, rest) = take_u32(rest)?;
        let (noted_at, rest) = take_u32(rest)?;
        let (noted, rest) = take_u32(rest)?;
        let (shared_at, rest) = take_u64(rest)?;
        let (shared, rest) = take_u64(rest)?;
        Some(Self {
            format,
            edges: [width, height],
            depth,
            layers,
            faces,
            levels,
            scheme,
            stretches: [(described_at, described), (noted_at, noted)],
            shared: (shared_at, shared),
            rest,
        })
    }
}

struct Level {
    offset: u64,
    length: u64,
    /// How long it is without the scheme it is packed by.
    unpacked: u64,
}

impl Level {
    fn take(bytes: &[u8]) -> Option<(Self, &[u8])> {
        let (offset, rest) = take_u64(bytes)?;
        let (length, rest) = take_u64(rest)?;
        let (unpacked, rest) = take_u64(rest)?;
        let level = Self {
            offset,
            length,
            unpacked,
        };
        Some((level, rest))
    }
}

/// What a data format descriptor says of a texture.
struct Described {
    /// Its colour model and its transfer function.
    model: u8,
    transfer: u8,
    /// Whether it has two samples: one of colour, and one of alpha.
    has_two: bool,
}

impl Described {
    /// A descriptor is its own length and one block after it, the basic one of
    /// Khronos: 24 bytes, and 16 for each of its samples.
    fn read(descriptor: &[u8]) -> Option<Self> {
        let (size, block) = take_u32(descriptor)?;
        let (0, rest) = take_u32(block)? else {
            return None;
        };
        // The version it is of, and how long it is.
        let (word, rest) = take_u32(rest)?;
        let is_whole = usize::try_from(size) == Ok(descriptor.len())
            && usize::try_from(word >> 16) == Ok(block.len());
        let has_two = match block.len() {
            40 => false,
            56 => true,
            _ => return None,
        };
        let ([model, _, transfer], _) = take(rest)?;
        is_whole.then_some(Self {
            model,
            transfer,
            has_two,
        })
    }
}

/// Holds what is said beside the texture to what a screen draws by: its
/// first row on top, and its channels where they are.
fn notes(mut rest: &[u8]) -> Result<(), Refusal> {
    while !rest.is_empty() {
        let (length, after) = take_u32(rest).ok_or(TEXTURE)?;
        let length = usize::try_from(length).map_err(|_| TEXTURE)?;
        let (note, after) = after.split_at_checked(length).ok_or(TEXTURE)?;
        // Each begins on a fourth byte.
        let filled = length.next_multiple_of(4).abs_diff(length);
        rest = after.get(filled..).unwrap_or_default();
        let mut parts = note.splitn(2, |byte| *byte == 0);
        let (Some(key), Some(value)) = (parts.next(), parts.next()) else {
            return Err(TEXTURE);
        };
        let value = value.strip_suffix(b"\0").unwrap_or(value);
        match key {
            b"KTXorientation" if value != b"rd" => return Err(TURNED),
            b"KTXswizzle" if value != b"rgba" => return Err(SWAPPED),
            _ => {}
        }
    }
    Ok(())
}
