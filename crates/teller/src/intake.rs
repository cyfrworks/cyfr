// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A new secret as a browser seals it: HPKE's base mode (RFC 9180) under
//! one suite, DHKEM(P-256, HKDF-SHA256), HKDF-SHA256 and AES-256-GCM, which
//! every browser's WebCrypto can speak.
//!
//! What is sealed is the canonical JSON of the fields the credential's kind
//! has. An API key and a chat platform's token have one: `{"value":"…"}`.

use hpke::aead::AesGcm256;
use hpke::kdf::HkdfSha256;
use hpke::kem::DhP256HkdfSha256;
use hpke::{Deserializable as _, Kem, OpModeR, single_shot_open};
use prima::teller::{Binding, CredentialKind, Sealed};
use prima::{Secret, b64};

use crate::keyring::{Intake, IntakePrivate};

/// What the intake key's name follows in HPKE's `info`.
const INFO: &str = "cyfr-teller/v1/intake";

/// The longest secret a request's head has room for.
const MAX_SECRET_BYTES: usize = 8 * 1024;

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

/// What `sealed` holds, if it was sealed to `intake` for `binding`.
pub(crate) fn open(
    intake: &Intake,
    binding: &Binding,
    sealed: &Sealed,
) -> Result<Secret<Vec<u8>>, Unopened> {
    if sealed.kid != intake.kid {
        return Err(Unopened);
    }
    let aad = binding.canonical().map_err(|_| Unopened)?;
    unseal(
        &intake.private,
        [INFO, &intake.kid].concat().as_bytes(),
        &b64::decode_url(&sealed.enc).ok_or(Unopened)?,
        &b64::decode_url(&sealed.ciphertext).ok_or(Unopened)?,
        aad.as_bytes(),
    )
}

/// The credential in `document`, if it has exactly the fields of `kind`,
/// and in them what a credential of that kind can be. It is read where it
/// lies: its characters are ones no JSON escapes and every header takes. A
/// chat platform's token goes in a path as well, so it is one segment's.
pub(crate) fn credential(kind: CredentialKind, document: &Secret<Vec<u8>>) -> Option<&str> {
    let in_segment = |b: u8| b.is_ascii_alphanumeric() || b"-._~!$&'()*+,=:@".contains(&b);
    let in_header = |b: u8| b.is_ascii_graphic() && !b"\"\\".contains(&b);
    let value = std::str::from_utf8(document.expose_secret())
        .ok()?
        .strip_prefix("{\"value\":\"")?
        .strip_suffix("\"}")
        .filter(|value| (1..=MAX_SECRET_BYTES).contains(&value.len()))?;
    let fits = match kind {
        CredentialKind::ApiKey => value.bytes().all(in_header),
        CredentialKind::Chat => value.bytes().all(in_segment),
        CredentialKind::Bundle
        | CredentialKind::Oauth
        | CredentialKind::OauthClient
        | CredentialKind::Registry
        | CredentialKind::Signing => false,
    };
    fits.then_some(value)
}

#[cfg(test)]
mod tests {
    use hpke::{Serializable as _, single_shot_seal_with_rng};

    use super::*;
    use crate::keyring::Keyring;
    use crate::testing::{Draws, Scratch, binding, seal_as_a_browser};

    fn document(text: &str) -> Secret<Vec<u8>> {
        Secret::new(text.as_bytes().to_vec())
    }

    /// The suite's own case in the vectors RFC 9180 was published with
    /// (cfrg/draft-irtf-cfrg-hpke, 5f503c5): mode 0, KEM 0x0010, KDF
    /// 0x0001, AEAD 0x0002, the first message.
    #[test]
    fn rfc_9180() {
        let hex = |text: &str| prima::testkit::unhex(&text.into());
        let ikm = hex("a0ce15d49e28bd47a18a97e147582d814b08cbe00109fed5ec27d1b4e9f6f5e3");
        let (private, _) = DhP256HkdfSha256::derive_keypair(&ikm);
        assert_eq!(
            private.to_bytes().to_vec(),
            hex("317f915db7bc629c48fe765587897e01e282d3e8445f79f27f65d031a88082b2")
        );
        let enc = hex(concat!(
            "04c06b4f6bebc7bb495cb797ab753f911aff80aefb86fd8b6fcc35525f3ab5f0",
            "3e0b21bd31a86c6048af3cb2d98e0d3bf01da5cc4c39ff5370d331a4f1f7d5a4e0"
        ));
        let ciphertext = hex(concat!(
            "58c61a45059d0c5704560e9d88b564a8b63f1364b8d1fcb3c4c6ddc1d2917424",
            "65e902cd216f8908da49f8f96f"
        ));
        let info = b"Ode on a Grecian Urn";
        let open = |info: &[u8], aad: &[u8]| unseal(&private, info, &enc, &ciphertext, aad);
        let opened = open(info, b"Count-0").unwrap();
        assert_eq!(opened.expose_secret(), b"Beauty is truth, truth beauty");
        assert!(open(info, b"Count-1").is_err());
        assert!(open(b"Ode", b"Count-0").is_err());
    }

    #[test]
    fn a_secret_opens_for_what_the_browser_showed_and_nothing_else() {
        let keyring = Keyring::load(&Scratch::new().folder(), true).unwrap();
        let intake = keyring.intake();
        let sealed = seal_as_a_browser(&intake.public(), &binding(), b"{\"value\":\"sk-1\"}");
        let opened = open(intake, &binding(), &sealed).unwrap();
        assert_eq!(credential(CredentialKind::ApiKey, &opened), Some("sk-1"));

        let mut other = binding();
        other.revision += 1;
        assert!(open(intake, &other, &sealed).is_err());
        let another = Keyring::load(&Scratch::new().folder(), true).unwrap();
        assert!(open(another.intake(), &binding(), &sealed).is_err());
        let renamed = Sealed {
            kid: "k1".to_owned(),
            ..sealed.clone()
        };
        assert!(open(intake, &binding(), &renamed).is_err());
        for broken in ["", "BA", &sealed.enc.replacen('B', "A", 1)] {
            let broken = Sealed {
                enc: broken.to_owned(),
                ..sealed.clone()
            };
            assert!(open(intake, &binding(), &broken).is_err());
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
        assert!(open(intake, &binding(), &sealed).is_err());
    }

    #[test]
    fn a_document_has_its_kinds_field_and_no_other() {
        use CredentialKind::{ApiKey, Chat, Signing};
        for (kind, text, held) in [
            (ApiKey, r#"{"value":"sk-a/b+c="}"#, Some("sk-a/b+c=")),
            (Chat, r#"{"value":"123:AB-c_d"}"#, Some("123:AB-c_d")),
            (ApiKey, r#"{"api_key":"sk"}"#, None),
            (Chat, r#"{"value":"12/3"}"#, None),
            (Signing, r#"{"value":"sk"}"#, None),
            (ApiKey, r#"{"value":""}"#, None),
            (ApiKey, r#"{"value": "sk"}"#, None),
            (ApiKey, r#"{"value":"sk","x":"y"}"#, None),
            (ApiKey, r#"{"value":"s\u006b"}"#, None),
            (ApiKey, r#"{"value":"s k"}"#, None),
            (ApiKey, "{\"value\":\"sk\r\nx: y\"}", None),
            (ApiKey, r#"{"value":"é"}"#, None),
            (ApiKey, "sk", None),
            (Chat, r#"{"value":"123/../x"}"#, None),
            (Chat, r#"{"value":"123?x"}"#, None),
            (Chat, r#"{"value":"123%2f"}"#, None),
        ] {
            assert_eq!(credential(kind, &document(text)), held, "{text}");
        }
        let long = |bytes| document(&format!("{{\"value\":\"{}\"}}", "k".repeat(bytes)));
        assert!(credential(ApiKey, &long(MAX_SECRET_BYTES)).is_some());
        assert!(credential(ApiKey, &long(MAX_SECRET_BYTES + 1)).is_none());
    }
}
