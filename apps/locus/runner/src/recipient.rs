// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The key pair a runner draws for an attempt whose guest asks for a
//! credential's value, and what opens a value sealed to it.
//!
//! CYFR holds the attempt's two other keys (`crate::auth`), since it derived
//! them, and so would read whatever is sealed under them alone. A credential's
//! value is therefore sealed to a key of the runner's own, by the one program
//! that keeps credentials (`cyfr-teller`), inside the call's answer: HPKE's
//! base mode (RFC 9180) with DHKEM(P-256, HKDF-SHA256), HKDF-SHA256 and
//! AES-256-GCM, its `info` `RUNNER` and its associated data the call's fields
//! (`context`), so it opens as the answer to that one call. That program takes
//! a key only on the word of this runner's Locus, whose signature the service
//! answers on the control channel (`crate::control`, `recipient` and
//! `vouched`): neither CYFR nor a guest can put a key of its own in its place.
//!
//! The private half never leaves the process: it is drawn at the attempt's
//! first ask, is in no `Debug`, and is cleared when the attempt ends.
//! `contracts/vectors/host_api.json` holds the values a call's answer carries.

use std::sync::{Arc, OnceLock};

use hpke::aead::AesGcm256;
use hpke::kdf::HkdfSha256;
use hpke::kem::DhP256HkdfSha256;
use hpke::rand_core::UnwrapErr;
use hpke::{Deserializable as _, Kem, OpModeR, Serializable as _, single_shot_open};
use zeroize::Zeroizing;

use crate::auth::CallFields;
use crate::wire::{decode_base64url, encode_base64url};

/// What the teller seals a value to a runner as: HPKE's `info`.
pub const RUNNER: &str = "cyfr-teller/v1/runner";

/// The label of what a value disclosed to a runner is bound to.
pub const DISCLOSED_LABEL: &str = "cyfr-locus/v1/runtime/disclosed";

/// The bytes of an uncompressed point of P-256, and of an Ed25519 signature.
pub const PUBLIC_KEY_BYTES: usize = 65;
pub const SIGNATURE_BYTES: usize = 64;

struct Pair {
    // Cleared when it is dropped (`p256::SecretKey`).
    private: <DhP256HkdfSha256 as Kem>::PrivateKey,
    public_key: String,
}

/// An attempt's key pair, drawn when it is first asked for. A clone is the
/// same pair.
#[derive(Clone, Default)]
pub struct Recipient(Arc<OnceLock<Pair>>);

impl std::fmt::Debug for Recipient {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Recipient(..)")
    }
}

/// A value that was not sealed to this pair as the answer to this call, or
/// that is none.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Unopened;

impl Recipient {
    /// The pair of a private key's bytes, as a vector file writes one.
    pub fn of(private: &[u8]) -> Option<Recipient> {
        let private = <DhP256HkdfSha256 as Kem>::PrivateKey::from_bytes(private).ok()?;
        let public = DhP256HkdfSha256::sk_to_pk(&private);
        let recipient = Recipient::default();
        let _ = recipient.0.set(Pair {
            private,
            public_key: encode_base64url(&public.to_bytes()),
        });
        Some(recipient)
    }

    fn pair(&self) -> &Pair {
        self.0.get_or_init(|| {
            // A runner that cannot read the system's random source can seal
            // and draw nothing, and ends (`crate::host`).
            let mut draws = UnwrapErr(getrandom::SysRng);
            let (private, public) = DhP256HkdfSha256::gen_keypair_with_rng(&mut draws);
            Pair {
                private,
                public_key: encode_base64url(&public.to_bytes()),
            }
        })
    }

    /// Its public half: an uncompressed point in unpadded base64url.
    pub fn public_key(&self) -> &str {
        &self.pair().public_key
    }

    /// What `enc` and `ciphertext`, each in unpadded base64url, hold as the
    /// answer to the call `fields` names.
    pub fn open(
        &self,
        fields: &CallFields,
        enc: &str,
        ciphertext: &str,
    ) -> Result<Zeroizing<Vec<u8>>, Unopened> {
        let context = context(fields).ok_or(Unopened)?;
        let enc = decode_base64url(enc).ok_or(Unopened)?;
        let ciphertext = decode_base64url(ciphertext).ok_or(Unopened)?;
        let enc = <DhP256HkdfSha256 as Kem>::EncappedKey::from_bytes(&enc).map_err(|_| Unopened)?;
        single_shot_open::<AesGcm256, HkdfSha256, DhP256HkdfSha256>(
            &OpModeR::Base,
            &self.pair().private,
            &enc,
            RUNNER.as_bytes(),
            &ciphertext,
            context.as_bytes(),
        )
        .map(Zeroizing::new)
        .map_err(|_| Unopened)
    }
}

/// What the value that answers the call `fields` names is bound to: the label
/// and each of the call's fields, one per line. None where a field is one no
/// header carries.
pub fn context(fields: &CallFields) -> Option<String> {
    let mut lines = vec![DISCLOSED_LABEL.to_owned()];
    lines.extend(fields.values().ok()?);
    Some(lines.join("\n"))
}

/// Whether `text` is `bytes` bytes in unpadded base64url, in its one spelling.
pub(crate) fn is_of(text: &str, bytes: usize) -> bool {
    decode_base64url(text)
        .is_some_and(|read| read.len() == bytes && encode_base64url(&read) == text)
}

/// Whether `text` is a public key as the control channel carries one.
pub fn is_public_key(text: &str) -> bool {
    is_of(text, PUBLIC_KEY_BYTES)
        && decode_base64url(text)
            .is_some_and(|point| <DhP256HkdfSha256 as Kem>::PublicKey::from_bytes(&point).is_ok())
}

/// Whether `text` is of a signature's length. Whose it is is the teller's to
/// say, which verifies it.
pub fn is_signature(text: &str) -> bool {
    is_of(text, SIGNATURE_BYTES)
}
