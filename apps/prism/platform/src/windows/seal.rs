// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How Windows seals a seed. The person's own data-protection key is around
//! it always: what it protects opens for them alone, once they have signed in.
//! Where the machine has a TPM 2.0, what is protected so was sealed by that
//! chip before, under its storage root key, and opens by that chip alone.
//!
//! A machine that has the chip seals with it or not at all. A key says how it
//! was sealed, so one from before a chip was switched on opens as it did.

use std::ffi::c_void;
use std::slice;

use prism_host::keys::{HolderKind, Seed};
use windows::Win32::Foundation::{HLOCAL, TBS_E_TPM_NOT_FOUND};
use windows::Win32::Security::Cryptography::{
    CERT_KEY_SPEC, CRYPT_INTEGER_BLOB, CRYPTPROTECT_UI_FORBIDDEN, CryptProtectData,
    CryptUnprotectData, MS_PLATFORM_CRYPTO_PROVIDER, NCRYPT_FLAGS, NCRYPT_KEY_HANDLE,
    NCRYPT_PROV_HANDLE, NCRYPT_SEALING_FLAG, NCRYPT_SILENT_FLAG, NCryptDecrypt, NCryptEncrypt,
    NCryptOpenKey, NCryptOpenStorageProvider, TPM_RSA_SRK_SEAL_KEY,
};
use windows::Win32::System::TpmBaseServices::{
    TPM_DEVICE_INFO, TPM_VERSION_20, Tbsi_GetDeviceInfo,
};
use windows::core::{HRESULT, Owned, PCWSTR, Result};
use zeroize::{Zeroize as _, Zeroizing};

use crate::sealed::Seal;

/// What is open in memory, for as long as it is needed.
type Open = Zeroizing<Vec<u8>>;

/// What stands before a seed the chip has sealed, and before one it has not.
const BY_CHIP: u8 = 1;
const BY_NONE: u8 = 0;

/// The key that a machine's chip seals with, by the names Windows has for it.
pub trait Chip: Send + Sync {
    const PROVIDER: PCWSTR;
    const KEY: PCWSTR;
    /// How the key is asked to seal and to open.
    const SEALS: NCRYPT_FLAGS;
    fn is_there(&self) -> Result<bool>;
}

pub struct Tpm;

impl Chip for Tpm {
    const PROVIDER: PCWSTR = MS_PLATFORM_CRYPTO_PROVIDER;
    const KEY: PCWSTR = TPM_RSA_SRK_SEAL_KEY;
    const SEALS: NCRYPT_FLAGS = NCRYPT_FLAGS(NCRYPT_SEALING_FLAG);

    /// Whether Windows has one of version 2.0. One of an earlier kind is none.
    #[expect(unsafe_code, reason = "Windows alone knows of the chip")]
    fn is_there(&self) -> Result<bool> {
        let mut tpm = TPM_DEVICE_INFO::default();
        let (size, to) = (size_of_val(&tpm), (&raw mut tpm).cast());
        // SAFETY: `to` is of `size` bytes, any of which are such a value.
        let said = HRESULT(unsafe { Tbsi_GetDeviceInfo(size as u32, to) }.cast_signed());
        if said == TBS_E_TPM_NOT_FOUND {
            return Ok(false);
        }
        said.ok()?;
        Ok(tpm.tpmVersion == TPM_VERSION_20)
    }
}

pub struct Windows<C>(pub C);

impl<C: Chip> Seal for Windows<C> {
    fn kind(&self, sealed: &[u8]) -> HolderKind {
        match sealed.first() {
            Some(&BY_CHIP) => HolderKind::Chip,
            _ => HolderKind::Software,
        }
    }

    fn seal(&self, seed: &Seed) -> Option<Vec<u8>> {
        let sealed = || -> Result<_> {
            Ok(if self.0.is_there()? {
                (BY_CHIP, protect(&by::<C>(NCryptEncrypt, seed.bytes())?)?)
            } else {
                (BY_NONE, protect(seed.bytes())?)
            })
        };
        let (by, sealed) = sealed().ok()?;
        Some([&[by], &*sealed].concat())
    }

    fn open(&self, sealed: &[u8]) -> Option<Seed> {
        let (by, sealed) = sealed.split_first()?;
        let opened = unprotect(sealed).ok()?;
        let opened = match *by {
            BY_CHIP => self::by::<C>(NCryptDecrypt, &opened).ok()?,
            BY_NONE => opened,
            _ => return None,
        };
        let mut seed = Zeroizing::new([0; 32]);
        if opened.len() != seed.len() {
            return None;
        }
        seed.copy_from_slice(&opened);
        Some(Seed::new(seed))
    }
}

/// `NCryptEncrypt` or `NCryptDecrypt`, which are asked alike.
type Crypt = unsafe fn(
    NCRYPT_KEY_HANDLE,
    Option<&[u8]>,
    Option<*const c_void>,
    Option<&mut [u8]>,
    *mut u32,
    NCRYPT_FLAGS,
) -> Result<()>;

/// What the chip's key makes of `bytes` by `crypt`.
#[expect(unsafe_code, reason = "a key of Windows' has no safe way in")]
fn by<C: Chip>(crypt: Crypt, bytes: &[u8]) -> Result<Open> {
    let mut provider = NCRYPT_PROV_HANDLE::default();
    // SAFETY: `provider` is written to, and the name is a constant.
    unsafe { NCryptOpenStorageProvider(&mut provider, C::PROVIDER, 0) }?;
    // SAFETY: it was just opened, and nothing else closes it.
    let provider = unsafe { Owned::new(provider) };
    let (mut key, none) = (NCRYPT_KEY_HANDLE::default(), CERT_KEY_SPEC(0));
    // SAFETY: `key` is written to, the provider is open, and the name is a
    // constant.
    unsafe { NCryptOpenKey(*provider, &mut key, C::KEY, none, NCRYPT_SILENT_FLAG) }?;
    // SAFETY: it was just opened, and nothing else closes it.
    let key = unsafe { Owned::new(key) };
    let mut size = 0;
    // SAFETY: the key is open, and with nowhere to write to the call says how
    // much there will be.
    unsafe { crypt(*key, Some(bytes), None, None, &mut size, C::SEALS) }?;
    let mut made = Zeroizing::new(vec![0; size as usize]);
    // SAFETY: the key is open, and the call is told how long `made` is.
    unsafe {
        crypt(
            *key,
            Some(bytes),
            None,
            Some(&mut made),
            &mut size,
            C::SEALS,
        )
    }?;
    made.truncate(size as usize);
    Ok(made)
}

/// `bytes` as Windows is handed what it only reads.
fn read_only(bytes: &[u8]) -> CRYPT_INTEGER_BLOB {
    CRYPT_INTEGER_BLOB {
        cbData: u32::try_from(bytes.len()).expect("a sealed seed is short"),
        pbData: bytes.as_ptr().cast_mut(),
    }
}

/// `bytes` under the person's own data-protection key.
#[expect(unsafe_code, reason = "Windows' data protection has no safe way in")]
fn protect(bytes: &[u8]) -> Result<Vec<u8>> {
    let (bytes, mut made) = (read_only(bytes), CRYPT_INTEGER_BLOB::default());
    // SAFETY: both are there for the call, which reads the one and writes the
    // other.
    unsafe {
        CryptProtectData(
            &bytes,
            PCWSTR::null(),
            None,
            None,
            None,
            CRYPTPROTECT_UI_FORBIDDEN,
            &mut made,
        )
    }?;
    // SAFETY: the call filled it.
    Ok(unsafe { taken(made) }.to_vec())
}

#[expect(unsafe_code, reason = "Windows' data protection has no safe way in")]
fn unprotect(bytes: &[u8]) -> Result<Open> {
    let (bytes, mut made) = (read_only(bytes), CRYPT_INTEGER_BLOB::default());
    // SAFETY: both are there for the call, which reads the one and writes the
    // other.
    unsafe {
        CryptUnprotectData(
            &bytes,
            None,
            None,
            None,
            None,
            CRYPTPROTECT_UI_FORBIDDEN,
            &mut made,
        )
    }?;
    // SAFETY: the call filled it.
    Ok(unsafe { taken(made) })
}

/// What Windows made, out of its memory, which is overwritten and freed.
///
/// # Safety
///
/// `made` is what a call of the data protection filled, and is given once.
#[expect(unsafe_code, reason = "what Windows made is in memory of its own")]
unsafe fn taken(made: CRYPT_INTEGER_BLOB) -> Open {
    // SAFETY: it is Windows' to free, and freed nowhere else.
    let _memory = unsafe { Owned::new(HLOCAL(made.pbData.cast())) };
    // SAFETY: it is as long as it says, and nobody else has it.
    let bytes = unsafe { slice::from_raw_parts_mut(made.pbData, made.cbData as usize) };
    let open = Zeroizing::new(bytes.to_vec());
    bytes.zeroize();
    open
}

#[cfg(test)]
mod tests;
