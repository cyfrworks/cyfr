// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A new secret as a browser seals it: HPKE's base mode (RFC 9180) under
//! one suite, DHKEM(P-256, HKDF-SHA256), HKDF-SHA256 and AES-256-GCM, which
//! every browser's WebCrypto can speak.
//!
//! What is sealed is a credential's document (`document.rs`).

use hpke::aead::AesGcm256;
use hpke::kdf::HkdfSha256;
use hpke::kem::DhP256HkdfSha256;
use hpke::{Deserializable as _, Kem, OpModeR, single_shot_open};
use prima::teller::{Binding, Sealed};
use prima::{Secret, b64};

use crate::keyring::{IntakePrivate, Keyring};

/// What the intake key's name follows in HPKE's `info`.
const INFO: &str = "cyfr-teller/v1/intake";

/// A secret that was sealed to another key or for other facts, or bytes
/// that are none.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Unopened;

fn unseal(
    private: &IntakePrivate,
    info: &[u8],
    enc: &[u8],
    ciphertext: &[u8],
    aad: &[u8],
) -> Result<Secret<Vec<u8>>, Unopened> {
    let enc = <DhP256HkdfSha256 as Kem>::EncappedKey::from_bytes(enc).map_err(|_| Unopened)?;
    single_shot_open::<AesGcm256, HkdfSha256, DhP256HkdfSha256>(
        &OpModeR::Base,
        private,
        &enc,
        info,
        ciphertext,
        aad,
    )
    .map(Secret::new)
    .map_err(|_| Unopened)
}

/// What `sealed` holds, if it was sealed for `binding` to a key that still
/// opens at `now`.
pub(crate) fn open(
    keyring: &Keyring,
    now: u64,
    binding: &Binding,
    sealed: &Sealed,
) -> Result<Secret<Vec<u8>>, Unopened> {
    let intake = keyring.intake_of(&sealed.kid, now).ok_or(Unopened)?;
    let aad = binding.canonical().map_err(|_| Unopened)?;
    unseal(
        &intake.private,
        [INFO, &intake.kid].concat().as_bytes(),
        &b64::decode_url(&sealed.enc).ok_or(Unopened)?,
        &b64::decode_url(&sealed.ciphertext).ok_or(Unopened)?,
        aad.as_bytes(),
    )
}

#[cfg(test)]
mod tests {
    use hpke::aead::Aead as _;
    use hpke::kdf::Kdf as _;
    use hpke::{Serializable as _, single_shot_seal_with_rng};

    use super::*;
    use crate::document::Document;
    use crate::keyring;
    use crate::testing::{Draws, Scratch, binding, seal_as_a_browser};

    /// The one pair of keys a sender of the vectors drew.
    struct Drawn(Vec<u8>);

    impl hpke::rand_core::TryRng for Drawn {
        type Error = std::convert::Infallible;

        fn try_next_u32(&mut self) -> Result<u32, Self::Error> {
            panic!("a sender draws the input of its key alone")
        }

        fn try_next_u64(&mut self) -> Result<u64, Self::Error> {
            panic!("a sender draws the input of its key alone")
        }

        fn try_fill_bytes(&mut self, bytes: &mut [u8]) -> Result<(), Self::Error> {
            bytes.copy_from_slice(&std::mem::take(&mut self.0));
            Ok(())
        }
    }

    impl hpke::rand_core::TryCryptoRng for Drawn {}

    /// The suite's own case in the vectors RFC 9180 was published with.
    #[test]
    fn rfc_9180() {
        let vectors = prima::testkit::own_vectors("teller_intake");
        let case = vectors.section("rfc_9180");
        let hex = |name: &str| prima::testkit::unhex(&case[name]);
        let (private, public) = DhP256HkdfSha256::derive_keypair(&hex("ikm_r"));
        assert_eq!(private.to_bytes().to_vec(), hex("private_key_r"));
        assert_eq!(public.to_bytes().to_vec(), hex("public_key_r"));
        let open =
            |info: &[u8], aad: &[u8]| unseal(&private, info, &hex("enc"), &hex("ciphertext"), aad);
        let opened = open(&hex("info"), &hex("aad")).unwrap();
        assert!(*opened.expose_secret() == hex("plaintext"));
        assert!(open(&hex("info"), b"Count-1").is_err());
        assert!(open(b"Ode", &hex("aad")).is_err());
    }

    /// One secret of each kind, as another implementation sealed it: each
    /// opens, is one of its kind, and is sealed to the same bytes here from
    /// the same draw.
    #[test]
    fn teller_intake() {
        use prima::testkit::text;
        let vectors = prima::testkit::own_vectors("teller_intake");
        vectors.assert_sections(
            &["suite", "rfc_9180", "keyring", "intake", "cases", "refused"],
            &[],
        );
        assert_eq!(
            *vectors.section("suite"),
            serde_json::json!({
                "kem": DhP256HkdfSha256::KEM_ID,
                "kdf": HkdfSha256::KDF_ID,
                "aead": AesGcm256::AEAD_ID,
                "info": INFO,
            })
        );
        let keyring = crate::testing::vectors_keyring();
        let intake = serde_json::to_value(keyring.intake().public()).unwrap();
        assert_eq!(intake, *vectors.section("intake"));
        let public = b64::decode_url(text(&intake["public_key"])).unwrap();
        let public = <DhP256HkdfSha256 as Kem>::PublicKey::from_bytes(&public).unwrap();
        for case in vectors.cases("cases") {
            let binding: Binding = serde_json::from_value(case["binding"].clone()).unwrap();
            assert_eq!(binding.canonical().unwrap(), case["aad"], "{}", case["why"]);
            let sealed: Sealed = serde_json::from_value(case["sealed"].clone()).unwrap();
            let opened = open(&keyring, 0, &binding, &sealed).unwrap();
            let document = text(&case["document"]).as_bytes();
            assert!(opened.expose_secret() == document, "{}", case["why"]);
            let read = Document::read(binding.kind, &opened).expect("a credential of its kind");
            assert!(read.is_a_persons());

            let ephemeral = &case["ephemeral"];
            let ikm = b64::decode_url(text(&ephemeral["ikm"])).unwrap();
            let (private, _) = DhP256HkdfSha256::derive_keypair(&ikm);
            let private = b64::encode_url(&private.to_bytes());
            assert_eq!(private, text(&ephemeral["private_key"]));
            let (enc, ciphertext) =
                single_shot_seal_with_rng::<AesGcm256, HkdfSha256, DhP256HkdfSha256>(
                    &hpke::OpModeS::Base,
                    &public,
                    [INFO, &sealed.kid].concat().as_bytes(),
                    document,
                    text(&case["aad"]).as_bytes(),
                    &mut Drawn(ikm),
                )
                .unwrap();
            assert_eq!(b64::encode_url(&enc.to_bytes()), sealed.enc);
            assert_eq!(b64::encode_url(&ciphertext), sealed.ciphertext);
        }
        for case in vectors.cases("refused") {
            let binding: Binding = serde_json::from_value(case["binding"].clone()).unwrap();
            let sealed: Sealed = serde_json::from_value(case["sealed"].clone()).unwrap();
            let refused = match open(&keyring, 0, &binding, &sealed) {
                Err(Unopened) => "binding_mismatch",
                Ok(opened) if Document::read(binding.kind, &opened).is_none() => "kind_refused",
                Ok(_) => "nothing",
            };
            assert_eq!(refused, case["refused"], "{}", case["why"]);
        }
    }

    #[test]
    fn a_secret_opens_for_what_the_browser_showed_and_nothing_else() {
        let keyring = Keyring::load(&Scratch::new().folder(), true).unwrap();
        let intake = keyring.intake();
        let sealed = seal_as_a_browser(&intake.public(), &binding(), b"{\"value\":\"sk-1\"}");
        let now = keyring::now();
        let opened = open(&keyring, now, &binding(), &sealed).unwrap();
        assert_eq!(opened.expose_secret(), b"{\"value\":\"sk-1\"}");

        let mut other = binding();
        other.revision += 1;
        assert!(open(&keyring, now, &other, &sealed).is_err());
        let another = Keyring::load(&Scratch::new().folder(), true).unwrap();
        assert!(open(&another, now, &binding(), &sealed).is_err());
        let renamed = Sealed {
            kid: "k1".to_owned(),
            ..sealed.clone()
        };
        assert!(open(&keyring, now, &binding(), &renamed).is_err());
        for broken in ["", "BA", &sealed.enc.replacen('B', "A", 1)] {
            let broken = Sealed {
                enc: broken.to_owned(),
                ..sealed.clone()
            };
            assert!(open(&keyring, now, &binding(), &broken).is_err());
        }
    }

    /// The key's name is part of what is sealed, and not only a hint of
    /// which key to try.
    #[test]
    fn a_secret_sealed_without_the_keys_name_does_not_open() {
        let keyring = Keyring::load(&Scratch::new().folder(), true).unwrap();
        let intake = keyring.intake();
        let public = b64::decode_url(&intake.public().public_key).unwrap();
        let (enc, ciphertext) =
            single_shot_seal_with_rng::<AesGcm256, HkdfSha256, DhP256HkdfSha256>(
                &hpke::OpModeS::Base,
                &<DhP256HkdfSha256 as Kem>::PublicKey::from_bytes(&public).unwrap(),
                INFO.as_bytes(),
                b"{\"value\":\"sk-1\"}",
                binding().canonical().unwrap().as_bytes(),
                &mut Draws,
            )
            .unwrap();
        let sealed = Sealed {
            kid: intake.kid.clone(),
            enc: b64::encode_url(&enc.to_bytes()),
            ciphertext: b64::encode_url(&ciphertext),
        };
        assert!(open(&keyring, keyring::now(), &binding(), &sealed).is_err());
    }
}
