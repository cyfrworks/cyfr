// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Values sealed so that they open only as what they were sealed for.
//!
//! A sealed value is `base64url(iv ‖ tag ‖ ciphertext)` under AES-256-GCM,
//! its additional data a label and the fields it is bound to, one per line.
//! The caller draws the IV, fresh for every value.
//!
//! Nothing of a key is left on the stack once a call returns: what the
//! cipher made of it there is zeroed (`wipe_cipher_stack`), which takes
//! `CIPHER_STACK_BYTES` of the thread's stack below the call.

use aes_gcm::aead::{Aead as _, KeyInit as _, Payload};
use aes_gcm::{Aes256Gcm, Nonce};
use zeroize::{Zeroize as _, Zeroizing};

use crate::b64;
use crate::mac::{Field, InvalidField, Key, lines};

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

/// `payload` sealed or opened, and then the stack the cipher used wiped.
fn gcm(
    key: &Key,
    iv: &[u8; IV_BYTES],
    payload: Payload<'_, '_>,
    way: Way,
) -> Result<Vec<u8>, aes_gcm::Error> {
    let done = gcm_below(key, iv, payload, way);
    wipe_cipher_stack();
    done
}

/// The cipher's whole life, its key's expansion included, in a frame of its
/// own below `gcm`'s, so that the wipe reaches every copy it makes: built
/// inline in its caller, the cipher's constructor expands the schedule into
/// the caller's frame, which a wipe below that frame never reaches.
#[inline(never)]
fn gcm_below(
    key: &Key,
    iv: &[u8; IV_BYTES],
    payload: Payload<'_, '_>,
    way: Way,
) -> Result<Vec<u8>, aes_gcm::Error> {
    let cipher = Aes256Gcm::new(key.expose_secret().into());
    match way {
        Way::Seal => cipher.encrypt(&Nonce::from(*iv), payload),
        Way::Open => cipher.decrypt(&Nonce::from(*iv), payload),
    }
}

/// The most stack `gcm_below` writes below `gcm`'s frame on any backend `aes`
/// picks at run time on x86_64 (VAES-512, VAES-256, AES-NI or its fixsliced
/// software), in a debug or a release build: 18,912 bytes at most, VAES-512's
/// in a debug build, rounded up to five pages.
const CIPHER_STACK_BYTES: usize = 20 * 1024;

/// Zeroes the stack an AES-GCM call just used below `gcm`'s frame. The
/// cipher's constructor expands the key's schedule into `gcm_below`'s frame
/// and the x86 backends copy it into their own (VAES-512 broadcasts each round
/// key into a local the cipher's drop never reaches), and those frames stay in
/// the thread's stack after the call.
#[inline(never)]
fn wipe_cipher_stack() {
    let mut below = [0u64; CIPHER_STACK_BYTES / 8];
    below.zeroize();
    std::hint::black_box(&below);
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::secret::Secret;

    #[test]
    fn a_value_opens_only_as_what_it_was_sealed_for() {
        let key = Secret::new([7; 32]);
        let fields = [Field::Text("a"), Field::Integer(2)];
        for bytes in 0..8 {
            let plain = vec![1; bytes];
            let sealed = seal(&key, "label", &fields, &plain, &[9; IV_BYTES]).unwrap();
            assert_eq!(sealed.len(), sealed_len(bytes));
            assert_eq!(*open(&key, "label", &fields, &sealed).unwrap(), plain);
            assert_eq!(open(&key, "other", &fields, &sealed), Err(Unsealable));
            assert_eq!(open(&key, "label", &fields[..1], &sealed), Err(Unsealable));
            assert_eq!(
                open(&Secret::new([8; 32]), "label", &fields, &sealed),
                Err(Unsealable)
            );
        }
        assert_eq!(open(&key, "label", &fields, "AAAA"), Err(Unsealable));
        assert!(seal(&key, "label", &[Field::Text("a b")], b"", &[0; IV_BYTES]).is_err());
    }
}
