// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A secret as it is kept:
//!
//! ```text
//! 0x05 │ label length │ label │ wrapped data key (12 + 32 + 16) │ nonce (12) │ ciphertext │ tag (16)
//! ```
//!
//! in unpadded base64url. Each has a data key of its own, wrapped under a
//! key derived from the master key the label names, the home and the
//! credential's kind. Both layers are bound to the version and to the
//! canonical `Binding`, and the wrapping to the label as well.

use aes_gcm::aead::{Aead as _, KeyInit as _, Payload};
use aes_gcm::{Aes256Gcm, Nonce};
use hkdf::Hkdf;
use prima::teller::{Binding, CredentialKind, Envelope};
use prima::{Secret, b64, mac};
use sha2::Sha256;
use zeroize::Zeroizing;

use crate::keyring::{Keyring, random};

const VERSION: u8 = 0x05;
const NONCE_BYTES: usize = 12;
const TAG_BYTES: usize = 16;
const KEY_BYTES: usize = 32;
const WRAPPED_BYTES: usize = NONCE_BYTES + KEY_BYTES + TAG_BYTES;

/// Bytes that are no envelope of this binding under these keys, or a
/// binding nothing can be sealed under. Which of them is not said.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Unopened;

const fn kind_name(kind: CredentialKind) -> &'static str {
    match kind {
        CredentialKind::ApiKey => "api_key",
        CredentialKind::Bundle => "bundle",
        CredentialKind::Oauth => "oauth",
        CredentialKind::OauthClient => "oauth_client",
        CredentialKind::Registry => "registry",
        CredentialKind::Chat => "chat",
        CredentialKind::Signing => "signing",
    }
}

fn wrapping_key(master: &mac::Key, binding: &Binding) -> Zeroizing<[u8; KEY_BYTES]> {
    let mut key = Zeroizing::new([0; KEY_BYTES]);
    Hkdf::<Sha256>::new(
        Some(binding.home.as_str().as_bytes()),
        master.expose_secret(),
    )
    .expand_multi_info(
        &[b"cyfr/v2/vault/", kind_name(binding.kind).as_bytes()],
        key.as_mut_slice(),
    )
    .expect("HKDF-SHA256 derives 32 bytes");
    key
}

/// The version and the binding: what the secret itself is bound to.
fn bound_to(binding: &Binding) -> Result<Vec<u8>, Unopened> {
    let mut bytes = vec![VERSION];
    bytes.extend(binding.canonical().map_err(|_| Unopened)?.as_bytes());
    Ok(bytes)
}

/// `nonce ‖ ciphertext ‖ tag`, under a nonce drawn for it.
fn encrypt(key: &[u8; KEY_BYTES], msg: &[u8], aad: &[u8]) -> Vec<u8> {
    let nonce = *random::<NONCE_BYTES>();
    let sealed = Aes256Gcm::new(key.into())
        .encrypt(&Nonce::from(nonce), Payload { msg, aad })
        .expect("AES-GCM seals any message a frame carries");
    [nonce.as_slice(), &sealed].concat()
}

fn decrypt(
    key: &[u8; KEY_BYTES],
    sealed: &[u8],
    aad: &[u8],
) -> Result<Zeroizing<Vec<u8>>, Unopened> {
    let (nonce, msg) = sealed.split_first_chunk().ok_or(Unopened)?;
    let nonce: &[u8; NONCE_BYTES] = nonce;
    Aes256Gcm::new(key.into())
        .decrypt(&Nonce::from(*nonce), Payload { msg, aad })
        .map(Zeroizing::new)
        .map_err(|_| Unopened)
}

/// What the wrapping of a data key is bound to: the label as well.
fn wrapped_to(bound: &[u8], label: &str) -> Vec<u8> {
    [bound, label.as_bytes()].concat()
}

/// The envelope of `sealed`, whose data key is `data_key`, under the
/// primary master key.
fn wrap(
    keyring: &Keyring,
    binding: &Binding,
    bound: &[u8],
    data_key: &[u8; KEY_BYTES],
    sealed: &[u8],
) -> Result<Envelope, Unopened> {
    let (label, master) = keyring.primary();
    let wrapped = encrypt(
        &wrapping_key(master, binding),
        data_key,
        &wrapped_to(bound, label),
    );
    let length = u8::try_from(label.len()).map_err(|_| Unopened)?;
    let bytes = [&[VERSION, length], label.as_bytes(), &wrapped, sealed].concat();
    Ok(Envelope(b64::encode_url(&bytes)))
}

/// `secret`, sealed for keeping as `binding`'s.
pub(crate) fn seal(
    keyring: &Keyring,
    binding: &Binding,
    secret: &Secret<Vec<u8>>,
) -> Result<Envelope, Unopened> {
    let bound = bound_to(binding)?;
    let data_key = random::<KEY_BYTES>();
    let sealed = encrypt(&data_key, secret.expose_secret(), &bound);
    wrap(keyring, binding, &bound, &data_key, &sealed)
}

/// An envelope taken apart, its data key unwrapped and what it seals not
/// opened yet.
struct Unwrapped {
    /// The label of the master key it was wrapped under.
    label: String,
    bound: Vec<u8>,
    data_key: Zeroizing<Vec<u8>>,
    sealed: Vec<u8>,
}

impl Unwrapped {
    fn read(keyring: &Keyring, binding: &Binding, envelope: &Envelope) -> Result<Self, Unopened> {
        let bytes = b64::decode_url(&envelope.0).ok_or(Unopened)?;
        let [VERSION, length, rest @ ..] = bytes.as_slice() else {
            return Err(Unopened);
        };
        let (label, rest) = rest
            .split_at_checked(usize::from(*length))
            .ok_or(Unopened)?;
        let label = std::str::from_utf8(label).map_err(|_| Unopened)?;
        let (wrapped, sealed) = rest.split_at_checked(WRAPPED_BYTES).ok_or(Unopened)?;
        let master = keyring.master(label).ok_or(Unopened)?;
        let bound = bound_to(binding)?;
        let data_key = decrypt(
            &wrapping_key(master, binding),
            wrapped,
            &wrapped_to(&bound, label),
        )?;
        Ok(Self {
            label: label.to_owned(),
            bound,
            data_key,
            sealed: sealed.to_vec(),
        })
    }

    fn data_key(&self) -> Result<&[u8; KEY_BYTES], Unopened> {
        self.data_key.first_chunk().ok_or(Unopened)
    }

    fn open(&self) -> Result<Secret<Vec<u8>>, Unopened> {
        let mut secret = decrypt(self.data_key()?, &self.sealed, &self.bound)?;
        Ok(prima::secret::from_wire(&mut secret))
    }
}

/// What `envelope` holds, if it was sealed as `binding`'s and nothing else.
pub(crate) fn open(
    keyring: &Keyring,
    binding: &Binding,
    envelope: &Envelope,
) -> Result<Secret<Vec<u8>>, Unopened> {
    Unwrapped::read(keyring, binding, envelope)?.open()
}

/// Why an envelope is not sealed again.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum NotResealed {
    Unopened,
    /// `narrower` is not within the envelope's own binding.
    Widened,
}

impl From<Unopened> for NotResealed {
    fn from(_: Unopened) -> Self {
        Self::Unopened
    }
}

/// `envelope` as `narrower`'s, under the primary master key. One that only
/// has an older master key to leave keeps its data key and every byte that
/// was sealed with it; any other is sealed anew.
pub(crate) fn reseal(
    keyring: &Keyring,
    binding: &Binding,
    envelope: &Envelope,
    narrower: &Binding,
) -> Result<Envelope, NotResealed> {
    let unwrapped = Unwrapped::read(keyring, binding, envelope)?;
    // Opened even where it is not sealed anew: an envelope whose secret was
    // changed is not carried to the next key as if it were whole.
    let secret = unwrapped.open()?;
    if !narrower.is_within(binding) {
        return Err(NotResealed::Widened);
    }
    if narrower == binding && unwrapped.label != keyring.primary().0 {
        let data_key = unwrapped.data_key()?;
        return Ok(wrap(
            keyring,
            binding,
            &unwrapped.bound,
            data_key,
            &unwrapped.sealed,
        )?);
    }
    Ok(seal(keyring, narrower, &secret)?)
}

#[cfg(test)]
mod tests {
    use prima::dest::{HostPattern, Method, PathPrefix, Scheme};
    use prima::placement::Placement;

    use super::*;
    use crate::document::Document;
    use crate::testing::{Scratch, binding};

    fn keyring() -> Keyring {
        Keyring::load(&Scratch::new().folder(), true).unwrap()
    }

    fn secret() -> Secret<Vec<u8>> {
        Secret::new(b"{\"value\":\"sk-1\"}".to_vec())
    }

    #[test]
    fn an_envelope_has_the_layout_it_names_and_is_new_each_time() {
        let keyring = keyring();
        let one = seal(&keyring, &binding(), &secret()).unwrap();
        let two = seal(&keyring, &binding(), &secret()).unwrap();
        let (one, two) = (
            b64::decode_url(&one.0).unwrap(),
            b64::decode_url(&two.0).unwrap(),
        );
        assert_eq!(one[..4], [0x05, 2, b'k', b'1']);
        assert_eq!(one.len(), 4 + 60 + 12 + secret().expose_secret().len() + 16);
        // The data key's nonce, the wrapped key and the secret's nonce.
        for part in [4..16, 16..64, 64..76] {
            assert_ne!(one[part.clone()], two[part]);
        }
    }

    #[test]
    fn any_other_binding_opens_nothing() {
        let keyring = keyring();
        let sealed = seal(&keyring, &binding(), &secret()).unwrap();
        let opened = open(&keyring, &binding(), &sealed).unwrap();
        assert!(opened.eq_ct(&secret()));

        let mut others = vec![binding(); 13];
        others[0].home = prima::HomeId::parse("abcdefghijklmnoq").unwrap();
        others[1].athanor =
            prima::AthanorId::parse("ath_01a09fee-045b-770b-b745-a62792bb8799").unwrap();
        others[2].entry =
            prima::EntryId::parse("ent_01a09fee-045b-770b-b745-a62792bb8790").unwrap();
        others[3].revision += 1;
        others[4].kind = CredentialKind::Chat;
        others[5].disclosable = true;
        others[6].destination.port = 444;
        others[7].destination.scheme = Scheme::Http;
        others[8].destination.hosts[0] = HostPattern::parse("api.openai.con").unwrap();
        others[9].destination.methods.push(Method::Get);
        others[10].destination.paths = vec![PathPrefix::parse("/v2").unwrap()];
        others[11].placement = Some(Placement::declared("x-note: {}"));
        others[12].placement = None;
        for other in others {
            assert_ne!(other, binding());
            assert!(open(&keyring, &other, &sealed).is_err(), "{other:?}");
        }
    }

    #[test]
    fn any_other_byte_opens_nothing() {
        let keyring = keyring();
        let sealed = seal(&keyring, &binding(), &secret()).unwrap();
        let bytes = b64::decode_url(&sealed.0).unwrap();
        let opens =
            |bytes: &[u8]| open(&keyring, &binding(), &Envelope(b64::encode_url(bytes))).is_ok();
        assert!(opens(&bytes));
        for at in 0..bytes.len() {
            let mut changed = bytes.clone();
            changed[at] ^= 1;
            assert!(!opens(&changed), "byte {at}");
            assert!(!opens(&bytes[..at]), "the first {at} bytes");
        }
        for version in (0..=u8::MAX).filter(|version| *version != VERSION) {
            let mut changed = bytes.clone();
            changed[0] = version;
            assert!(!opens(&changed), "version {version}");
        }
        assert!(open(&self::keyring(), &binding(), &sealed).is_err());
    }

    /// Written by another implementation than this one.
    #[test]
    fn the_vectors_open_and_leave_an_older_master_key() {
        let keyring = crate::testing::vectors_keyring();
        let (primary, _) = keyring.primary();
        let vectors = prima::testkit::own_vectors("teller_wire");
        for case in vectors.cases("envelopes") {
            let why = &case["why"];
            let binding: Binding = serde_json::from_value(case["binding"].clone()).unwrap();
            let envelope: Envelope = serde_json::from_value(case["envelope"].clone()).unwrap();
            let document = case["document"].as_str().unwrap().as_bytes();
            let opened = open(&keyring, &binding, &envelope).unwrap();
            assert!(opened.expose_secret() == document, "{why}");
            assert!(Document::read(binding.kind, &opened).is_some(), "{why}");

            // One under the primary key is sealed anew, and one under a key
            // before it keeps every byte that its data key sealed.
            let resealed = reseal(&keyring, &binding, &envelope, &binding).unwrap();
            let opened = open(&keyring, &binding, &resealed).unwrap();
            assert!(opened.expose_secret() == document, "{why}");
            let parts = |envelope: &Envelope| {
                let bytes = b64::decode_url(&envelope.0).unwrap();
                let (head, sealed) = bytes.split_at(4 + WRAPPED_BYTES);
                (head.to_vec(), sealed.to_vec())
            };
            let ((head, before), (new_head, after)) = (parts(&envelope), parts(&resealed));
            assert_eq!(new_head[2..4], *primary.as_bytes(), "{why}");
            assert_ne!(head[4..], new_head[4..], "{why}");
            assert_eq!(case["label"] == primary, before != after, "{why}");
        }
    }

    #[test]
    fn an_envelope_is_sealed_again_for_less_and_never_for_more() {
        let keyring = keyring();
        let sealed = seal(&keyring, &binding(), &secret()).unwrap();
        let mut narrower = binding();
        narrower.revision += 1;
        narrower.destination.paths = vec![PathPrefix::parse("/v1/chat").unwrap()];
        let resealed = reseal(&keyring, &binding(), &sealed, &narrower).unwrap();
        assert!(
            open(&keyring, &narrower, &resealed)
                .unwrap()
                .eq_ct(&secret())
        );
        assert!(open(&keyring, &binding(), &resealed).is_err());
        assert_eq!(
            reseal(&keyring, &narrower, &resealed, &binding()),
            Err(NotResealed::Widened)
        );
        // What does not open is nothing's to narrow.
        assert_eq!(
            reseal(&keyring, &narrower, &sealed, &narrower),
            Err(NotResealed::Unopened)
        );
    }
}
