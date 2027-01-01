// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a secret passes between this program and the keyring: under a key that
//! the two agree on for one visit, by the way every Secret Service has for it
//! (`dh-ietf1024-sha256-aes128-cbc-pkcs7`).
//!
//! It keeps nobody of the person's own from the secret, who may ask the keyring
//! for it as well. It keeps the secret out of what the bus and its client leave
//! behind in memory, which is nobody's here to overwrite.
//!
//! KDE's wallet reads and writes a number as one that may be below zero, and
//! two kinds come out of that as others than they went in. So those are never
//! agreed on, with any keyring: another is drawn.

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

/// How often another number is drawn before the keyring is given up: about one
/// in 170 is misread.
const TRIES: usize = 8;

/// Agrees on a key with a keyring that `answers` the number it is told with its
/// own, and with whatever goes with that. None where it says no number that a
/// key follows from.
pub fn agree<T, E>(
    answers: impl FnMut(&[u8]) -> Result<(Vec<u8>, T), E>,
) -> Result<Option<(T, Agreed)>, E> {
    agree_by(Offer::drawn, answers)
}

/// The same, with each half of this program's `drawn` as it is told to be.
fn agree_by<T, E>(
    mut drawn: impl FnMut() -> Offer,
    mut answers: impl FnMut(&[u8]) -> Result<(Vec<u8>, T), E>,
) -> Result<Option<(T, Agreed)>, E> {
    for _ in 0..TRIES {
        let offer = drawn();
        let (theirs, with) = answers(&offer.public)?;
        if let Some(agreed) = offer.agreed(&theirs) {
            return Ok(Some((with, agreed)));
        }
    }
    Ok(None)
}

/// This program's half of the agreement, and what the keyring is told of it.
struct Offer {
    secret: Zeroizing<[u8; U256::BYTES]>,
    public: [u8; U1024::BYTES],
}

impl Offer {
    fn drawn() -> Self {
        loop {
            let mut secret = Zeroizing::new([0; U256::BYTES]);
            SystemDraw.fill(&mut *secret);
            if let Some(offer) = Self::of(secret) {
                return offer;
            }
        }
    }

    /// None where KDE's wallet would take the number for a shorter one: below
    /// zero, a byte of ones says nothing before one whose first bit is set.
    fn of(secret: Zeroizing<[u8; U256::BYTES]>) -> Option<Self> {
        let public = raised(&GENERATOR, &U256::from_be_slice(&*secret));
        let is_misread = public[0] == 0xff && public[1] >= 0x80;
        (!is_misread).then_some(Self { secret, public })
    }

    /// The key that follows from what the keyring answers. None where that is no
    /// number of the group, or where the two would not have the same key: of a
    /// shared number that begins with a zero, KDE's wallet leaves that out.
    fn agreed(self, theirs: &[u8]) -> Option<Agreed> {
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
        let shared = Zeroizing::new(raised(&theirs, &U256::from_be_slice(&*self.secret)));
        if shared[0] == 0 {
            return None;
        }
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

    /// The half whose secret is `number`, or none where that is not told.
    fn half(number: u16) -> Option<Offer> {
        let mut secret = Zeroizing::new([0; U256::BYTES]);
        secret[U256::BYTES - 2..].copy_from_slice(&number.to_be_bytes());
        Offer::of(secret)
    }

    /// Two that agree, by numbers that nobody misreads.
    fn two() -> (Offer, Offer) {
        (half(2001).unwrap(), half(2002).unwrap())
    }

    #[test]
    fn two_that_agree_open_what_the_other_sealed() {
        for _ in 0..8 {
            let (one, other) = two();
            let (says, answers) = (one.public, other.public);
            let (one, other) = (one.agreed(&answers).unwrap(), other.agreed(&says).unwrap());
            let seed = Seed::drawn(&SystemDraw);
            let (with, sealed) = one.seal(&seed);
            assert_eq!(other.open(&with, &sealed).unwrap().key(), seed.key());
            // Nobody else does, and nothing that was changed on its way.
            let stranger = half(2003).unwrap().agreed(&says).unwrap();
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
        let (one, other) = two();
        let (says, answers) = (one.public, other.public);
        let seed = Seed::drawn(&SystemDraw);
        let (with, sealed) = one.agreed(&answers).unwrap().seal(&seed);
        let longer = [&[0], says.as_slice()].concat();
        let opened = other.agreed(&longer).unwrap().open(&with, &sealed);
        assert_eq!(opened.unwrap().key(), seed.key());
    }

    /// Each of the two was a key that KDE's wallet had another of: about one
    /// signature in 170 failed there.
    #[test]
    fn a_number_that_is_misread_is_never_agreed_on() {
        // It begins with ff fb.
        assert!(half(2183).is_none());
        // With ff 5d it is read as it is.
        assert_eq!(half(2161).unwrap().public[..2], [0xff, 0x5d]);
        // What these two share begins with 00 9e.
        let (one, other) = (half(2001).unwrap(), half(2083).unwrap());
        let (says, answers) = (one.public, other.public);
        assert!(one.agreed(&answers).is_none() && other.agreed(&says).is_none());
    }

    /// Whether a key follows is told by the two numbers alone, so the halves
    /// here are known ones: a drawn half has no key follow from a good answer
    /// about once in 256 times, where what the two share begins with a zero.
    #[test]
    fn another_is_drawn_until_a_key_follows() {
        // The keyring's half each time, and whether a key follows from it with
        // this program's half of that time: a number of no group, one whose
        // shared number begins with a zero, and one that a key follows from.
        let theirs = [
            vec![1],
            half(2083).unwrap().public.to_vec(),
            half(2002).unwrap().public.to_vec(),
        ];
        let mine = [2003, 2001, 2001];
        let mut told = Vec::new();
        let mut halves = mine.iter().map(|number| half(*number).unwrap());
        let agreed = agree_by(
            || halves.next().expect("no more is drawn once a key follows"),
            |said| {
                told.push(said.to_vec());
                Ok::<_, ()>((theirs[told.len() - 1].clone(), told.len()))
            },
        );
        // The key is the one of the answer it follows from, and what came with
        // that answer comes with it.
        let (with, key) = agreed.unwrap().unwrap();
        assert_eq!(with, 3);
        let seed = Seed::drawn(&SystemDraw);
        let (iv, sealed) = key.seal(&seed);
        let other = half(2002)
            .unwrap()
            .agreed(&half(2001).unwrap().public)
            .unwrap();
        assert_eq!(other.open(&iv, &sealed).unwrap().key(), seed.key());
        // Each time the keyring was told the half that was drawn for that time.
        let drawn: Vec<_> = mine
            .iter()
            .map(|number| half(*number).unwrap().public.to_vec())
            .collect();
        assert_eq!(told, drawn);

        // A keyring that is told of itself draws anew each time, and is given
        // up after as many tries as there are.
        let mut numbers = Vec::new();
        let never = agree(|mine| {
            numbers.push(mine.to_vec());
            Ok::<_, ()>((vec![1], ()))
        });
        assert!(never.unwrap().is_none());
        assert_eq!(numbers.len(), TRIES);
        numbers.sort();
        numbers.dedup();
        assert_eq!(numbers.len(), TRIES, "each time another number");
        assert!(agree(|_| Err::<(Vec<u8>, ()), _>("gone")).is_err());
    }
}
