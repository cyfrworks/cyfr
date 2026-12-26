// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a home and a person's devices say to each other, as bytes: the
//! certificate a home gives a device, the challenges the device proves its
//! key by, the messages of their channel, and what of a sign-in is written
//! beside them.
//!
//! All of it is rules alone. A clock is a `now` in Unix milliseconds, what
//! is random is handed in, a key that signs is the caller's (`Signer`), and
//! what is held between two messages is the caller's to hold.

pub mod app_sign_in;
pub mod cert;
mod fields;
pub mod login;
pub mod proof;
pub mod recovery;
pub mod unlock;
pub mod wire;

#[cfg(test)]
#[path = "../../tests/vectors/mod.rs"]
mod vectors;

pub use fields::Id;

/// Signs with one Ed25519 key, which it does not show.
pub trait Signer {
    fn sign(&self, message: &[u8]) -> [u8; 64];
}

impl Signer for ed25519_dalek::SigningKey {
    fn sign(&self, message: &[u8]) -> [u8; 64] {
        ed25519_dalek::Signer::sign(self, message).to_bytes()
    }
}
