// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Bytes sealed to a public key: HPKE's base mode (RFC 9180), under the one
//! suite there is. Whatever this crate seals to somebody, or opens as sealed
//! to it, goes through here, and says what for.

use getrandom::SysRng;
use hpke::aead::AesGcm256;
use hpke::kdf::HkdfSha256;
use hpke::kem::DhP256HkdfSha256;
use hpke::rand_core::{CryptoRng, UnwrapErr};
use hpke::{
    Deserializable as _, Kem, OpModeR, OpModeS, Serializable as _, single_shot_open,
    single_shot_seal_with_rng,
};
use prima::Secret;

use crate::keyring::IntakePrivate;

/// What something is sealed for. `info` begins with its label, so what is
/// sealed for one use opens for no other, though the key be the same. None is
/// empty or begins another: what follows it would be read in two ways.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Use {
    /// A secret a person typed, on its way to the teller that keeps it.
    Intake,
    /// A teller's files, on their way to the next machine's.
    Transfer,
    /// A value disclosed to a run, on its way to the runner that asked.
    Runner,
    /// The environment of a person's programs, on its way to the service that
    /// runs them.
    Session,
}

/// HPKE's `info`, which a use alone makes.
pub(crate) struct Info(Vec<u8>);

impl Use {
    const fn label(self) -> &'static str {
        match self {
            Self::Intake => "cyfr-teller/v1/intake",
            Self::Transfer => "cyfr-teller/v1/transfer",
            Self::Runner => "cyfr-teller/v1/runner",
            Self::Session => "cyfr-teller/v1/session",
        }
    }

    /// Its label, and the name of the key after that. A recipient's own key
    /// has none: it is drawn for one attempt, or one start of a service.
    pub(crate) fn info(self, kid: &str) -> Info {
        Info([self.label(), kid].concat().into_bytes())
    }
}

/// The system's random bytes, as `hpke` asks for them.
pub(crate) const fn draws() -> impl CryptoRng {
    UnwrapErr(SysRng)
}

/// `plaintext` sealed to `public`, an uncompressed point: the encapsulated key
/// and the ciphertext. None where that is no key.
pub(crate) fn seal(
    draws: &mut impl CryptoRng,
    public: &[u8],
    info: &Info,
    aad: &[u8],
    plaintext: &[u8],
) -> Option<(Vec<u8>, Vec<u8>)> {
    let public = <DhP256HkdfSha256 as Kem>::PublicKey::from_bytes(public).ok()?;
    let (mode, info) = (&OpModeS::Base, &info.0);
    let sealed = single_shot_seal_with_rng::<AesGcm256, HkdfSha256, DhP256HkdfSha256>(
        mode, &public, info, plaintext, aad, draws,
    );
    let (enc, ciphertext) = sealed.ok()?;
    Some((enc.to_bytes().to_vec(), ciphertext))
}

/// What was sealed to `private` for this and nothing else. None of what was
/// not, or is nothing that was sealed: which of these is not said.
pub(crate) fn open(
    private: &IntakePrivate,
    info: &Info,
    aad: &[u8],
    (enc, ciphertext): (&[u8], &[u8]),
) -> Option<Secret<Vec<u8>>> {
    let enc = <DhP256HkdfSha256 as Kem>::EncappedKey::from_bytes(enc).ok()?;
    let (mode, info) = (&OpModeR::Base, &info.0);
    let opened = single_shot_open::<AesGcm256, HkdfSha256, DhP256HkdfSha256>(
        mode, private, &enc, info, ciphertext, aad,
    );
    opened.map(Secret::new).ok()
}

#[cfg(test)]
pub(crate) mod tests {
    use std::convert::Infallible;

    use hpke::aead::Aead as _;
    use hpke::kdf::Kdf as _;
    use hpke::rand_core::{TryCryptoRng, TryRng};

    use super::*;

    /// The one pair of keys a sender of the vectors drew.
    pub(crate) struct Drawn(pub(crate) Vec<u8>);

    impl TryRng for Drawn {
        type Error = Infallible;

        fn try_next_u32(&mut self) -> Result<u32, Infallible> {
            panic!("a sender draws the input of its key alone")
        }

        fn try_next_u64(&mut self) -> Result<u64, Infallible> {
            panic!("a sender draws the input of its key alone")
        }

        fn try_fill_bytes(&mut self, bytes: &mut [u8]) -> Result<(), Infallible> {
            bytes.copy_from_slice(&std::mem::take(&mut self.0));
            Ok(())
        }
    }

    impl TryCryptoRng for Drawn {}

    /// The suite as a vector file says it, with the label of `of`.
    pub(crate) fn suite(of: Use) -> serde_json::Value {
        serde_json::json!({
            "kem": DhP256HkdfSha256::KEM_ID,
            "kdf": HkdfSha256::KDF_ID,
            "aead": AesGcm256::AEAD_ID,
            "info": of.label(),
        })
    }

    pub(crate) fn pair(ikm: &[u8]) -> (IntakePrivate, Vec<u8>) {
        let (private, public) = DhP256HkdfSha256::derive_keypair(ikm);
        (private, public.to_bytes().to_vec())
    }

    /// The suite's own case in the vectors RFC 9180 was published with.
    #[test]
    fn rfc_9180() {
        let vectors = prima::testkit::own_vectors("teller_intake");
        let case = vectors.section("rfc_9180");
        let hex = |name: &str| prima::testkit::unhex(&case[name]);
        let (private, public) = pair(&hex("ikm_r"));
        assert_eq!(private.to_bytes().to_vec(), hex("private_key_r"));
        assert_eq!(public, hex("public_key_r"));
        let sealed = (hex("enc"), hex("ciphertext"));
        let open = |info: &[u8], aad: &[u8]| {
            let info = Info(info.to_vec());
            open(&private, &info, aad, (&sealed.0, &sealed.1))
        };
        let opened = open(&hex("info"), &hex("aad")).unwrap();
        assert!(*opened.expose_secret() == hex("plaintext"));
        assert!(open(&hex("info"), b"Count-1").is_none());
        assert!(open(b"Ode", &hex("aad")).is_none());
    }

    /// Every use there is: one that is added and not here does not compile.
    const ALL: [Use; 4] = {
        match Use::Intake {
            Use::Intake | Use::Transfer | Use::Runner | Use::Session => {
                [Use::Intake, Use::Transfer, Use::Runner, Use::Session]
            }
        }
    };

    /// What another implementation sealed to each recipient of the carried
    /// wires, to the byte: a runner reads the first and Locus the second.
    #[test]
    fn what_is_disclosed_is_sealed_as_the_carried_wires_have_it() {
        let host = prima::testkit::vectors("host_api");
        let guarded = host.section("guarded_cases")["secret"].as_array().unwrap();
        let shown = host.cases("calls").iter().chain(guarded);
        let shown = shown.filter_map(|case| {
            let of = |key: &&serde_json::Value| key["attempt"] == case["fields"]["attempt"];
            let key = host.cases("recipients").iter().find(of)?;
            Some((Use::Runner, key, case.get("disclosed")?))
        });
        let backends = prima::testkit::vectors("locus_backends");
        let environment = (
            Use::Session,
            backends.section("recipient"),
            backends.section("seal"),
        );
        let mut seen = 0;
        for (of, key, sealed) in shown.chain([environment]) {
            let text = |name: &str| prima::testkit::text(&sealed[name]);
            let bytes = |text: &str| prima::b64::decode_url(text).unwrap();
            let public = bytes(prima::testkit::text(&key["public_key"]));
            let private = prima::testkit::unhex(&key["private_key_hex"]);
            let private = IntakePrivate::from_bytes(&private).unwrap();
            let (info, aad) = (of.info(""), text("context").as_bytes());
            let ikm = prima::testkit::unhex(&sealed["ikm_hex"]);
            let plaintext = text("plaintext").as_bytes();
            let made = seal(&mut Drawn(ikm), &public, &info, aad, plaintext).unwrap();
            assert_eq!(made, (bytes(text("enc")), bytes(text("ciphertext"))));
            let opened = open(&private, &info, aad, (&made.0, &made.1)).unwrap();
            assert!(opened.expose_secret() == plaintext);
            // Another use, and the place of another value.
            for other in ALL.into_iter().filter(|other| *other != of) {
                assert!(open(&private, &other.info(""), aad, (&made.0, &made.1)).is_none());
            }
            assert!(open(&private, &info, &aad[1..], (&made.0, &made.1)).is_none());
            seen += 1;
        }
        assert_eq!(seen, 4);
    }

    #[test]
    fn no_label_is_empty_or_begins_another() {
        for one in ALL {
            assert!(!one.label().is_empty());
            for other in ALL {
                let begins = one.label().starts_with(other.label());
                assert_eq!(begins, one == other, "{one:?} and {other:?}");
            }
        }
    }

    #[test]
    fn what_is_sealed_opens_for_its_use_and_its_name_alone() {
        let (private, public) = pair(&[7; 32]);
        for of in ALL {
            let (enc, sealed) =
                seal(&mut draws(), &public, &of.info("k-1"), b"aad", b"plain").unwrap();
            let opens = |private: &IntakePrivate, info: Info, aad: &[u8]| {
                open(private, &info, aad, (&enc, &sealed)).is_some()
            };
            for other in ALL {
                assert_eq!(
                    opens(&private, other.info("k-1"), b"aad"),
                    other == of,
                    "{of:?}, {other:?}"
                );
            }
            assert!(!opens(&private, of.info("k-2"), b"aad"));
            assert!(!opens(&private, of.info(""), b"aad"));
            assert!(!opens(&private, of.info("k-1"), b""));
            assert!(!opens(&pair(&[8; 32]).0, of.info("k-1"), b"aad"));
        }
        // Each is drawn anew.
        let sealed = || {
            seal(
                &mut draws(),
                &public,
                &Use::Transfer.info("k-1"),
                b"",
                b"plain",
            )
            .unwrap()
        };
        assert_ne!(sealed().0, sealed().0);
        for none in [&public[..64], &[4; 65], b""] {
            assert!(seal(&mut draws(), none, &Use::Intake.info(""), b"", b"").is_none());
        }
    }
}
