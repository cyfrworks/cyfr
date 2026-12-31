// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A new secret as a browser seals it, by HPKE (`hybrid.rs`): its suite is
//! one that every browser's WebCrypto can speak.
//!
//! What is sealed is a credential's document (`document.rs`).

use prima::teller::{Binding, Sealed};
use prima::{Secret, b64};

use crate::hybrid::{self, Use};
use crate::keyring::Keyring;

/// A secret that was sealed to another key or for other facts, or bytes
/// that are none.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Unopened;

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
    let enc = b64::decode_url(&sealed.enc).ok_or(Unopened)?;
    let ciphertext = b64::decode_url(&sealed.ciphertext).ok_or(Unopened)?;
    let info = Use::Intake.info(&intake.kid);
    let sealed = (&enc[..], &ciphertext[..]);
    hybrid::open(&intake.private, &info, aad.as_bytes(), sealed).ok_or(Unopened)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::document::Document;
    use crate::hybrid::draws;
    use crate::hybrid::tests::{Drawn, pair, suite};
    use crate::keyring;
    use crate::testing::{Scratch, binding, seal_as_a_browser};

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
        assert_eq!(*vectors.section("suite"), suite(Use::Intake));
        let keyring = crate::testing::vectors_keyring();
        let intake = serde_json::to_value(keyring.intake().public()).unwrap();
        assert_eq!(intake, *vectors.section("intake"));
        let public = b64::decode_url(text(&intake["public_key"])).unwrap();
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
            let private = b64::encode_url(&hpke::Serializable::to_bytes(&pair(&ikm).0));
            assert_eq!(private, text(&ephemeral["private_key"]));
            let info = Use::Intake.info(&sealed.kid);
            let aad = text(&case["aad"]).as_bytes();
            let made = hybrid::seal(&mut Drawn(ikm), &public, &info, aad, document).unwrap();
            assert_eq!(b64::encode_url(&made.0), sealed.enc);
            assert_eq!(b64::encode_url(&made.1), sealed.ciphertext);
        }
        for case in vectors.cases("refused") {
            let binding: Binding = serde_json::from_value(case["binding"].clone()).unwrap();
            let sealed: Sealed = serde_json::from_value(case["sealed"].clone()).unwrap();
            let opened = open(&keyring, 0, &binding, &sealed);
            let read = opened.map(|opened| {
                let read = Document::read(binding.kind, &opened);
                read.filter(Document::is_a_persons)
            });
            let refused = match read {
                Err(Unopened) => "binding_mismatch",
                Ok(None) => "kind_refused",
                Ok(Some(_)) => "nothing",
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
        let aad = binding().canonical().unwrap();
        for (name, opens) in [("", false), (&*intake.kid, true)] {
            let info = Use::Intake.info(name);
            let secret = b"{\"value\":\"sk-1\"}";
            let made = hybrid::seal(&mut draws(), &public, &info, aad.as_bytes(), secret).unwrap();
            let sealed = Sealed {
                kid: intake.kid.clone(),
                enc: b64::encode_url(&made.0),
                ciphertext: b64::encode_url(&made.1),
            };
            let opened = open(&keyring, keyring::now(), &binding(), &sealed);
            assert_eq!(opened.is_ok(), opens, "{name:?}");
        }
    }
}
