// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Randomness, from the operating system and nowhere else.

use prima::{Class, Reason, Refusal};

const UNAVAILABLE: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("entropy_unavailable"),
    "This CYFR can't do that right now. Try again in a moment.",
);

/// `N` bytes nobody can guess. A system that gives none is refused, and
/// nothing is made of anything weaker.
pub(crate) fn bytes<const N: usize>() -> Result<[u8; N], Refusal> {
    let mut drawn = [0; N];
    getrandom::fill(&mut drawn).map_err(|_| UNAVAILABLE)?;
    Ok(drawn)
}

/// The letters and digits a pairing code is written in: none that reads as
/// another.
const CODE_ALPHABET: &[u8; 32] = b"ABCDEFGHJKLMNPQRSTUVWXYZ23456789";

/// How many characters a pairing code has: 50 bits, tried five times at
/// most in the ten minutes it lasts.
pub(crate) const CODE_CHARS: usize = 10;

/// A new pairing code, each character one of 32 alike.
pub(crate) fn code() -> Result<String, Refusal> {
    let drawn = bytes::<CODE_CHARS>()?;
    let letter = |byte: &u8| char::from(CODE_ALPHABET[usize::from(byte & 31)]);
    Ok(drawn.iter().map(letter).collect())
}
