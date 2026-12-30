// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Values sealed so that they open only as what they were sealed for.
//!
//! A sealed value is `base64url(iv ‖ tag ‖ ciphertext)` under AES-256-GCM,
//! its additional data a label and the fields it is bound to, one per line.
//! The caller draws the IV, fresh for every value.
//!
//! Nothing of a key is left on the stack once a call returns
//! (`secret::leaving_nothing`).

use aes_gcm::aead::{Aead as _, KeyInit as _, Payload};
use aes_gcm::{Aes256Gcm, Nonce};
use zeroize::Zeroizing;

use crate::b64;
use crate::mac::{Field, InvalidField, Key, lines};
use crate::secret::leaving_nothing;

pub const IV_BYTES: usize = 12;
pub const TAG_BYTES: usize = 16;

/// A value that does not open under the key, label and fields given.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Unsealable;

/// `plaintext` sealed as `label` and `fields`.
pub fn seal(
    key: &Key,
    label: &str,
    fields: &[Field<'_>],
    plaintext: &[u8],
    iv: &[u8; IV_BYTES],
) -> Result<String, InvalidField> {
    let aad = lines(label, fields)?;
    let payload = Payload {
        msg: plaintext,
        aad: aad.as_bytes(),
    };
    // The cipher writes the tag last, and the wire carries it first.
    let sealed =
        gcm(key, iv, payload, Way::Seal).expect("AES-GCM seals any message a wire carries");
    let (ciphertext, tag) = sealed.split_at(sealed.len() - TAG_BYTES);
    Ok(b64::encode_url(&[iv.as_slice(), tag, ciphertext].concat()))
}

/// What `sealed` holds, opened as `label` and `fields`.
pub fn open(
    key: &Key,
    label: &str,
    fields: &[Field<'_>],
    sealed: &str,
) -> Result<Zeroizing<Vec<u8>>, Unsealable> {
    let aad = lines(label, fields).map_err(|_| Unsealable)?;
    let bytes = b64::decode_url_carried(sealed).ok_or(Unsealable)?;
    let (iv, rest) = bytes.split_first_chunk::<IV_BYTES>().ok_or(Unsealable)?;
    let (tag, ciphertext) = rest.split_first_chunk::<TAG_BYTES>().ok_or(Unsealable)?;
    let message = [ciphertext, tag.as_slice()].concat();
    let payload = Payload {
        msg: &message,
        aad: aad.as_bytes(),
    };
    gcm(key, iv, payload, Way::Open)
        .map(Zeroizing::new)
        .map_err(|_| Unsealable)
}

/// The characters `seal` writes for a plaintext of `bytes` bytes.
pub const fn sealed_len(bytes: usize) -> usize {
    (IV_BYTES + TAG_BYTES + bytes) * 4 / 3 + if (bytes + 1).is_multiple_of(3) { 0 } else { 1 }
}

#[derive(Clone, Copy)]
enum Way {
    Seal,
    Open,
}

/// `payload` sealed or opened. The cipher expands the key's schedule on the
/// stack, and the x86 backends copy it there (VAES-512 broadcasts each round
/// key into a local that the cipher's drop never reaches).
fn gcm(
    key: &Key,
    iv: &[u8; IV_BYTES],
    payload: Payload<'_, '_>,
    way: Way,
) -> Result<Vec<u8>, aes_gcm::Error> {
    leaving_nothing(|| {
        let cipher = Aes256Gcm::new(key.expose_secret().into());
        match way {
            Way::Seal => cipher.encrypt(&Nonce::from(*iv), payload),
            Way::Open => cipher.decrypt(&Nonce::from(*iv), payload),
        }
    })
}
