// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a browser seals for the teller, as the kernel's form does.

use hpke::aead::AesGcm256;
use hpke::kdf::HkdfSha256;
use hpke::kem::DhP256HkdfSha256;
use hpke::rand_core::{TryCryptoRng, TryRng};
use hpke::{Deserializable as _, Kem, OpModeS, Serializable as _, single_shot_seal_with_rng};
use prima::b64;
use prima::teller::{Binding, IntakeKey, Sealed};

/// The system's random bytes, as `hpke` asks for them.
struct Draws;

impl TryRng for Draws {
    type Error = std::convert::Infallible;

    fn try_next_u32(&mut self) -> Result<u32, Self::Error> {
        let mut bytes = [0; 4];
        self.try_fill_bytes(&mut bytes)?;
        Ok(u32::from_le_bytes(bytes))
    }

    fn try_next_u64(&mut self) -> Result<u64, Self::Error> {
        let mut bytes = [0; 8];
        self.try_fill_bytes(&mut bytes)?;
        Ok(u64::from_le_bytes(bytes))
    }

    fn try_fill_bytes(&mut self, bytes: &mut [u8]) -> Result<(), Self::Error> {
        getrandom::fill(bytes).unwrap();
        Ok(())
    }
}

impl TryCryptoRng for Draws {}

/// `document` as the kernel's form seals it (`teller_intake.json`).
pub fn seal_as_a_browser(key: &IntakeKey, binding: &Binding, document: &str) -> Sealed {
    let public = b64::decode_url(&key.public_key).unwrap();
    let (enc, ciphertext) = single_shot_seal_with_rng::<AesGcm256, HkdfSha256, DhP256HkdfSha256>(
        &OpModeS::Base,
        &<DhP256HkdfSha256 as Kem>::PublicKey::from_bytes(&public).unwrap(),
        format!("cyfr-teller/v1/intake{}", key.kid).as_bytes(),
        document.as_bytes(),
        binding.canonical().unwrap().as_bytes(),
        &mut Draws,
    )
    .unwrap();
    Sealed {
        kid: key.kid.clone(),
        enc: b64::encode_url(&enc.to_bytes()),
        ciphertext: b64::encode_url(&ciphertext),
    }
}
