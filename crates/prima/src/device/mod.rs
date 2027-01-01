// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a home and a person's devices say to each other, as bytes: the
//! certificate a home gives a device, what each of the two proves its key by,
//! the messages of their channel, and what of a sign-in is written beside them.
//! Sanctum is one end and the device's own host the other, and
//! both read this.
//!
//! All of it is rules alone. A clock is a `now` in Unix milliseconds, what
//! is random is handed in, a key that signs is the caller's (`Signer`), a
//! curve is the caller's to check (`identity::Verifier`), and what is held
//! between two messages is the caller's to hold.

pub mod came;
pub mod cert;
mod fields;
pub mod hello;
pub mod login;
pub mod proof;
pub mod unlock;
pub mod whose;
pub mod wire;

#[cfg(test)]
mod tests;

pub use fields::Id;

use crate::digest::Digest;

/// The code of the key `kid`, by which people tell one device from another: the
/// first 16 digits of its name.
pub fn code(kid: &Digest) -> String {
    kid.hex()[..16].to_owned()
}

/// The same as it is shown, in groups of four.
pub fn shown_code(kid: &Digest) -> String {
    let code = code(kid);
    let groups: Vec<&str> = (0..code.len())
        .step_by(4)
        .map(|at| &code[at..at + 4])
        .collect();
    groups.join(" ")
}

/// The most characters that a device's host shows of what a home says to it:
/// what its person is to do about it stands within them.
pub const MAX_SAID_CHARS: usize = 200;

/// Signs with one Ed25519 key, which it does not show.
pub trait Signer {
    fn sign(&self, message: &[u8]) -> [u8; 64];
}
