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

/// Signs with one Ed25519 key, which it does not show.
pub trait Signer {
    fn sign(&self, message: &[u8]) -> [u8; 64];
}
