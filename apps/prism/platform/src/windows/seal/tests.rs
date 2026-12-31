// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use windows::Win32::Security::Cryptography::{
    BCRYPT_RSA_ALGORITHM, MS_KEY_STORAGE_PROVIDER, NCRYPT_OVERWRITE_KEY_FLAG,
    NCRYPT_PAD_PKCS1_FLAG, NCryptCreatePersistedKey, NCryptDeleteKey, NCryptFinalizeKey,
};
use windows::core::w;

use super::*;

fn seed() -> Seed {
    Seed::new(Zeroizing::new([7; 32]))
}

/// Seals a seed, holds what comes of it to what has to be so of each, and
/// says how it is kept.
fn holds<C: Chip>(windows: &Windows<C>) -> (HolderKind, Vec<u8>) {
    let sealed = windows.seal(&seed()).unwrap();
    let is_there = windows.0.is_there().unwrap();
    assert_eq!(windows.kind(&sealed) == HolderKind::Chip, is_there);
    assert!(!sealed.windows(32).any(|part| part == seed().bytes()));
    assert_eq!(windows.open(&sealed).unwrap().bytes(), seed().bytes());
    // One seed is never sealed twice alike.
    assert_ne!(windows.seal(&seed()).unwrap(), sealed);
    for at in [1, sealed.len() - 1] {
        let mut damaged = sealed.clone();
        damaged[at] ^= 1;
        assert!(windows.open(&damaged).is_none(), "{at}");
    }
    // What says of a key that a chip has it opens by that chip or not at all,
    // and what the chip has sealed is no seed without it.
    for by in [BY_CHIP ^ BY_NONE ^ sealed[0], 2] {
        let mut other = sealed.clone();
        other[0] = by;
        assert!(windows.open(&other).is_none(), "{by}");
    }
    assert!(windows.open(&[]).is_none());
    (windows.kind(&sealed), sealed)
}

#[test]
fn this_machine_seals_a_seed_and_opens_it_again() {
    holds(&Windows(Tpm));
}

/// A machine with no chip.
struct Without;

impl Chip for Without {
    const PROVIDER: PCWSTR = w!("no provider");
    const KEY: PCWSTR = w!("no key");
    const SEALS: NCRYPT_FLAGS = NCRYPT_PAD_PKCS1_FLAG;

    fn is_there(&self) -> Result<bool> {
        Ok(false)
    }
}

/// What stands for a chip where there is none: a key that Windows keeps
/// itself, by the same calls.
struct Kept;

impl Chip for Kept {
    const PROVIDER: PCWSTR = MS_KEY_STORAGE_PROVIDER;
    const KEY: PCWSTR = w!("CYFR test: stands for a chip");
    const SEALS: NCRYPT_FLAGS = NCRYPT_PAD_PKCS1_FLAG;

    fn is_there(&self) -> Result<bool> {
        Ok(true)
    }
}

/// A chip that is there and does nothing it is asked, or is another machine's.
struct Failing;

impl Chip for Failing {
    const PROVIDER: PCWSTR = MS_KEY_STORAGE_PROVIDER;
    const KEY: PCWSTR = w!("CYFR test: a key nobody has made");
    const SEALS: NCRYPT_FLAGS = NCRYPT_PAD_PKCS1_FLAG;

    fn is_there(&self) -> Result<bool> {
        Ok(true)
    }
}

#[expect(unsafe_code, reason = "a key of Windows' has no safe way in")]
fn made() -> Owned<NCRYPT_KEY_HANDLE> {
    let mut provider = NCRYPT_PROV_HANDLE::default();
    // SAFETY: `provider` is written to, and the name is a constant.
    unsafe { NCryptOpenStorageProvider(&mut provider, Kept::PROVIDER, 0) }.unwrap();
    // SAFETY: it was just opened, and nothing else closes it.
    let provider = unsafe { Owned::new(provider) };
    let (mut key, none) = (NCRYPT_KEY_HANDLE::default(), CERT_KEY_SPEC(0));
    let anew = NCRYPT_OVERWRITE_KEY_FLAG;
    // SAFETY: `key` is written to, the provider is open, and the names are
    // constants.
    unsafe {
        NCryptCreatePersistedKey(
            *provider,
            &mut key,
            BCRYPT_RSA_ALGORITHM,
            Kept::KEY,
            none,
            anew,
        )
    }
    .unwrap();
    // SAFETY: it is the key that was just begun.
    unsafe { NCryptFinalizeKey(key, NCRYPT_SILENT_FLAG) }.unwrap();
    // SAFETY: nothing else closes it.
    unsafe { Owned::new(key) }
}

#[test]
#[expect(unsafe_code, reason = "a key of Windows' has no safe way in")]
fn a_chip_seals_or_there_is_no_key() {
    let key = made();
    let (kind, by_chip) = holds(&Windows(Kept));
    assert_eq!(kind, HolderKind::Chip);
    let (kind, by_none) = holds(&Windows(Without));
    assert_eq!(kind, HolderKind::Software);

    // A chip that is switched on later leaves the key before it as it was,
    // and one that is switched off opens its own again once it is back.
    assert_eq!(Windows(Kept).kind(&by_none), HolderKind::Software);
    assert_eq!(
        Windows(Kept).open(&by_none).unwrap().bytes(),
        seed().bytes()
    );
    assert!(Windows(Without).open(&by_chip).is_none());
    // Another machine's chip opens nothing, and one that fails seals nothing:
    // no key is made in its place without it.
    assert!(Windows(Failing).open(&by_chip).is_none());
    assert!(Windows(Failing).seal(&seed()).is_none());

    let key = std::mem::ManuallyDrop::new(key);
    // SAFETY: it is open, and this closes it too.
    unsafe { NCryptDeleteKey(**key, NCRYPT_SILENT_FLAG.0) }.unwrap();
}
