// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a secret passes between this program and the keyring: under a key that
//! the two agree on for one visit, by the way every Secret Service has for it
//! (`dh-ietf1024-sha256-aes128-cbc-pkcs7`).
//!
//! It keeps nobody of the person's own from the secret, who may ask the keyring
//! for it as well. It keeps the secret out of what the bus and its client leave
//! behind in memory, which is nobody's here to overwrite.

use aes::Aes128;
use cbc::cipher::block_padding::Pkcs7;
use cbc::cipher::{BlockModeDecrypt as _, BlockModeEncrypt as _, KeyIvInit as _};
use crypto_bigint::modular::{FixedMontyForm, FixedMontyParams};
use crypto_bigint::{Odd, U256, U1024};
use hkdf::Hkdf;
use prism_host::keys::Seed;
use prism_host::outside::{Draw, SystemDraw};
use sha2::Sha256;
use zeroize::Zeroizing;

pub const ALGORITHM: &str = "dh-ietf1024-sha256-aes128-cbc-pkcs7";

/// The second group of RFC 2409, whose generator is 2.
const PRIME: U1024 = U1024::from_be_hex(concat!(
    "ffffffffffffffffc90fdaa22168c234c4c6628b80dc1cd129024e088a67cc74",
    "020bbea63b139b22514a08798e3404ddef9519b3cd3a431b302b0a6df25f1437",
    "4fe1356d6d51c245e485b576625e7ec6f44c42e9a637ed6b0bff5cb6f406b7ed",
    "ee386bfb5a899fa5ae9f24117c4b1fe649286651ece65381ffffffffffffffff",
));
const GENERATOR: U1024 = U1024::from_u8(2);

const BLOCK_BYTES: usize = 16;
/// A seed with its padding, which is a block of its own.
const SEALED_BYTES: usize = 48;

fn raised(base: &U1024, to: &U256) -> [u8; U1024::BYTES] {
    let group = FixedMontyParams::new_vartime(Odd::new(PRIME).expect("a prime is odd"));
    let raised = FixedMontyForm::new(base, &group).pow(to).retrieve();
    raised.to_be_bytes().into()
}

/// This program's half of the agreement.
pub struct Offer(Zeroizing<[u8; U256::BYTES]>);

impl Offer {
    pub fn drawn() -> Self {
        let mut secret = Zeroizing::new([0; U256::BYTES]);
        SystemDraw.fill(&mut *secret);
        Self(secret)
    }

    /// What the keyring is told.
    pub fn public(&self) -> [u8; U1024::BYTES] {
        raised(&GENERATOR, &U256::from_be_slice(&*self.0))
    }

    /// The key that follows from what the keyring answers, or none where that is
    /// no number of the group.
    pub fn agreed(self, theirs: &[u8]) -> Option<Agreed> {
        // One says a number without the zeros it begins with, and another with
        // one that no number of the group has.
        let zeros = theirs.iter().take_while(|it| **it == 0).count();
        let theirs = &theirs[zeros..];
        let mut whole = [0; U1024::BYTES];
        let begins = whole.len().checked_sub(theirs.len())?;
        whole[begins..].copy_from_slice(theirs);
        let theirs = U1024::from_be_slice(&whole);
        let last = PRIME.wrapping_sub(&U1024::ONE);
        if theirs <= U1024::ONE || theirs >= last {
            return None;
        }
        let shared = Zeroizing::new(raised(&theirs, &U256::from_be_slice(&*self.0)));
        let mut key = Zeroizing::new([0; BLOCK_BYTES]);
        let derived = Hkdf::<Sha256>::new(None, &*shared).expand(&[], &mut *key);
        derived.ok().map(|()| Agreed(key))
    }
}

/// The key of one visit.
pub struct Agreed(Zeroizing<[u8; BLOCK_BYTES]>);

impl Agreed {
    /// What goes with `seed`, and the seed under the key.
    pub fn seal(&self, seed: &Seed) -> ([u8; BLOCK_BYTES], [u8; SEALED_BYTES]) {
        let mut with = [0; BLOCK_BYTES];
        SystemDraw.fill(&mut with);
        let mut sealed = [0; SEALED_BYTES];
        cbc::Encryptor::<Aes128>::new((&*self.0).into(), (&with).into())
            .encrypt_padded_b2b::<Pkcs7>(seed.bytes(), &mut sealed)
            .expect("a seed and its padding fit");
        (with, sealed)
    }

    /// The seed that is under the key, or none where it is no seed's.
    pub fn open(&self, with: &[u8], sealed: &[u8]) -> Option<Seed> {
        let with: &[u8; BLOCK_BYTES] = with.try_into().ok()?;
        let sealed: &[u8; SEALED_BYTES] = sealed.try_into().ok()?;
        let mut room = Zeroizing::new([0; SEALED_BYTES]);
        let opened = cbc::Decryptor::<Aes128>::new((&*self.0).into(), with.into())
            .decrypt_padded_b2b::<Pkcs7>(sealed, &mut *room)
            .ok()?;
        let mut seed = Zeroizing::new([0; 32]);
        if opened.len() != seed.len() {
            return None;
        }
        seed.copy_from_slice(opened);
        Some(Seed::new(seed))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn two_that_agree_open_what_the_other_sealed() {
        for _ in 0..8 {
            let (one, other) = (Offer::drawn(), Offer::drawn());
            let (says, answers) = (one.public(), other.public());
            let (one, other) = (one.agreed(&answers).unwrap(), other.agreed(&says).unwrap());
            let seed = Seed::drawn(&SystemDraw);
            let (with, sealed) = one.seal(&seed);
            assert_eq!(other.open(&with, &sealed).unwrap().key(), seed.key());
            // Nobody else does, and nothing that was changed on its way.
            let stranger = Offer::drawn().agreed(&says).unwrap();
            let opened = stranger.open(&with, &sealed);
            assert!(opened.is_none_or(|it| it.key() != seed.key()));
            assert!(other.open(&with, &sealed[..32]).is_none());
        }
    }

    /// Any of these would have the key be one that everybody knows.
    #[test]
    fn a_number_that_gives_the_key_away_is_refused() {
        let last = PRIME.wrapping_sub(&U1024::ONE);
        for theirs in [U1024::ZERO, U1024::ONE, last, PRIME, U1024::MAX] {
            let theirs: [u8; U1024::BYTES] = theirs.to_be_bytes().into();
            assert!(Offer::drawn().agreed(&theirs).is_none());
        }
        assert!(Offer::drawn().agreed(&[]).is_none());
        assert!(Offer::drawn().agreed(&[1; U1024::BYTES + 1]).is_none());
    }

    /// GNOME's keyring says every zero, and KDE's one before each number whose
    /// first bit is set.
    #[test]
    fn a_number_is_the_same_whatever_zeros_it_begins_with() {
        let (one, other) = (Offer::drawn(), Offer::drawn());
        let (says, answers) = (one.public(), other.public());
        let seed = Seed::drawn(&SystemDraw);
        let (with, sealed) = one.agreed(&answers).unwrap().seal(&seed);
        let longer = [&[0], says.as_slice()].concat();
        let opened = other.agreed(&longer).unwrap().open(&with, &sealed);
        assert_eq!(opened.unwrap().key(), seed.key());
        assert!(Offer::drawn().agreed(&[2]).is_some());
    }
}
