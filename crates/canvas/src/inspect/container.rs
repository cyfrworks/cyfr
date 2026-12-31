// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The container of a `.glb` or a `.vrm`: a header, one chunk that is the
//! description, and at most one more, which is what the description names
//! by places.

use prima::Refusal;

use super::bytes::take_u32;
use super::json::Json;
use super::refuse::{CONTAINER, VERSION, many};

pub(super) const MAGIC: &[u8] = b"glTF";
const DESCRIPTION: u32 = u32::from_le_bytes(*b"JSON");
const BESIDE: u32 = u32::from_le_bytes(*b"BIN\0");

/// What a file's description says, and the bytes beside it.
pub(super) fn open(bytes: &[u8]) -> Result<(Json<'_>, &[u8]), Refusal> {
    let rest = bytes.strip_prefix(MAGIC).ok_or(CONTAINER)?;
    let (version, rest) = take_u32(rest).ok_or(CONTAINER)?;
    if version != 2 {
        return Err(VERSION);
    }
    let (length, rest) = take_u32(rest).ok_or(CONTAINER)?;
    if u64::from(length) != many(bytes) {
        return Err(CONTAINER);
    }
    let (description, rest) = chunk(rest, DESCRIPTION).ok_or(CONTAINER)?;
    let (beside, rest) = if rest.is_empty() {
        (rest, rest)
    } else {
        chunk(rest, BESIDE).ok_or(CONTAINER)?
    };
    if !rest.is_empty() {
        return Err(CONTAINER);
    }
    Ok((Json::read(description)?, beside))
}

/// The chunk that comes next, which is of `kind` and ends on a fourth byte,
/// and what comes after it.
fn chunk(bytes: &[u8], kind: u32) -> Option<(&[u8], &[u8])> {
    let (length, rest) = take_u32(bytes)?;
    let (is, rest) = take_u32(rest)?;
    if is != kind || length % 4 != 0 {
        return None;
    }
    rest.split_at_checked(usize::try_from(length).ok()?)
}
