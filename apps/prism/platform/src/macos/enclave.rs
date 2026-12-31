// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The Secure Enclave, which seals a seed (`swift/Enclave.swift`). Every Mac
//! that CYFR runs on has one, and a Mac without one makes no key.

use prism_host::keys::{HolderKind, Seed};
use zeroize::Zeroizing;

use crate::sealed::Seal;

#[expect(unsafe_code, reason = "CryptoKit is Swift's")]
unsafe extern "C" {
    fn prism_enclave_seal(seed: *const u8, sealed: *mut u8, room: usize) -> usize;
    fn prism_enclave_open(sealed: *const u8, length: usize, seed: *mut u8) -> bool;
}

/// Twice what a sealed seed takes, and more.
const ROOM: usize = 1_024;

pub struct Enclave;

impl Seal for Enclave {
    fn kind(&self, _: &[u8]) -> HolderKind {
        HolderKind::Chip
    }

    #[expect(unsafe_code, reason = "CryptoKit is Swift's")]
    fn seal(&self, seed: &Seed) -> Option<Vec<u8>> {
        let mut sealed = vec![0; ROOM];
        // SAFETY: it reads the 32 bytes of `seed`, writes at most `ROOM` at
        // `sealed`, and keeps neither address.
        let length =
            unsafe { prism_enclave_seal(seed.bytes().as_ptr(), sealed.as_mut_ptr(), sealed.len()) };
        sealed.truncate(length);
        (length > 0).then_some(sealed)
    }

    #[expect(unsafe_code, reason = "CryptoKit is Swift's")]
    fn open(&self, sealed: &[u8]) -> Option<Seed> {
        let mut seed = Zeroizing::new([0; 32]);
        // SAFETY: it reads the bytes of `sealed`, writes the 32 of `seed`, and
        // keeps neither address.
        let is_open =
            unsafe { prism_enclave_open(sealed.as_ptr(), sealed.len(), seed.as_mut_ptr()) };
        is_open.then(|| Seed::new(seed))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_enclave_opens_what_it_sealed_and_nothing_else() {
        let seed = Seed::new(Zeroizing::new([7; 32]));
        let (one, other) = (Enclave.seal(&seed).unwrap(), Enclave.seal(&seed).unwrap());
        assert_ne!(one, other);
        assert!(!one.windows(32).any(|part| part == seed.bytes()));
        assert_eq!(Enclave.open(&one).unwrap().bytes(), seed.bytes());
        // The seed that was sealed to one key, and the other key.
        let mixed = [&one[..113], &other[113..]].concat();
        assert!(Enclave.open(&mixed).is_none());
        // What the Enclave signs its keys with is another's, as on every
        // other Mac.
        let mut elsewhere = one.clone();
        *elsewhere.last_mut().unwrap() ^= 1;
        assert!(Enclave.open(&elsewhere).is_none());
        assert!(Enclave.open(&one[..113]).is_none());
        assert!(Enclave.open(&[]).is_none());
    }
}
