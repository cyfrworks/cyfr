// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Stretches of a file, each found only where the file holds all of it.

/// The first `N` bytes, and what comes after them.
pub(super) fn take<const N: usize>(bytes: &[u8]) -> Option<([u8; N], &[u8])> {
    bytes
        .split_first_chunk()
        .map(|(first, rest)| (*first, rest))
}

/// The next number of four bytes, the least first, and what comes after it.
pub(super) fn take_u32(bytes: &[u8]) -> Option<(u32, &[u8])> {
    take(bytes).map(|(number, rest)| (u32::from_le_bytes(number), rest))
}

pub(super) fn take_u64(bytes: &[u8]) -> Option<(u64, &[u8])> {
    take(bytes).map(|(number, rest)| (u64::from_le_bytes(number), rest))
}

/// The `length` bytes that begin at `offset`.
pub(super) fn stretch(bytes: &[u8], offset: u64, length: u64) -> Option<&[u8]> {
    let from = usize::try_from(offset).ok()?;
    let length = usize::try_from(length).ok()?;
    bytes.get(from..)?.get(..length)
}
