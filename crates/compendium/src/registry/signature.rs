// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whether a release was signed by the key its namespace is held to.
//!
//! A signature comes as a Sigstore bundle, as `cosign` writes one for a key:
//! over the image manifest's own bytes, or over an in-toto statement about
//! what they hash to. The key is the one the namespace's policy names, and a
//! bundle names none that is believed. A certificate in place of a key says
//! who an account provider thought had signed, and is not one: a namespace
//! is held to a key or to nothing.

use p256::ecdsa::signature::Verifier as _;
use p256::ecdsa::signature::hazmat::PrehashVerifier as _;
use p256::ecdsa::{Signature, VerifyingKey};
use prima::digest::Digest;
use prima::json::{self, Value};
use prima::{Class, Reason, Refusal, b64};

/// What a bundle's media type begins with, whichever version it is of.
const BUNDLE: &str = "application/vnd.dev.sigstore.bundle";
const STATEMENT: &str = "application/vnd.in-toto+json";
/// What a statement that signs an image says it is. A key signs other
/// statements of the same image too: how it was built, what a scan found.
const TYPE: &str = "https://in-toto.io/Statement/v1";
const SIGNS: &str = "https://sigstore.dev/cosign/sign/v1";
pub(super) const MAX_BUNDLE_BYTES: usize = 64 * 1024;

const SIGNER_INVALID: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("signer_invalid"),
    "A signing key has to be an ECDSA P-256 public key in PEM format.",
);
pub(super) const NOT_SIGNED: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("signature_refused"),
    "This isn't signed with the key you set for its namespace.",
);

/// What of these the person of a pull can do something about.
#[cfg(test)]
pub(super) const MET: &[Refusal] = &[SIGNER_INVALID, NOT_SIGNED];

/// A P-256 key's SubjectPublicKeyInfo, before its point.
const SPKI: [u8; 26] = [
    0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, 0x06, 0x08, 0x2a,
    0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00,
];

/// The public key a namespace's releases are signed with.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Signer(VerifyingKey);

impl Signer {
    pub(crate) fn parse(pem: &str) -> Result<Self, Refusal> {
        let body = pem.trim().strip_prefix("-----BEGIN PUBLIC KEY-----");
        let body = body.and_then(|it| it.strip_suffix("-----END PUBLIC KEY-----"));
        let body: String = body.ok_or(SIGNER_INVALID)?.split_whitespace().collect();
        let der = b64::decode(&body).ok_or(SIGNER_INVALID)?;
        let point = der.strip_prefix(&SPKI).ok_or(SIGNER_INVALID)?;
        let key = VerifyingKey::from_sec1_bytes(point);
        key.map(Self).map_err(|_| SIGNER_INVALID)
    }

    /// The fingerprint of the key, by which it is told from every other.
    pub(crate) fn key(&self) -> Digest {
        let point = self.0.to_sec1_point(false);
        Digest::of(&[&SPKI[..], point.as_bytes()].concat())
    }

    /// Fails unless `bundle` is this key's signature of `digest`.
    pub(crate) fn verify(&self, bundle: &[u8], digest: Digest) -> Result<(), Refusal> {
        self.signed(bundle, digest).ok_or(NOT_SIGNED)
    }

    fn signed(&self, bundle: &[u8], digest: Digest) -> Option<()> {
        if bundle.len() > MAX_BUNDLE_BYTES {
            return None;
        }
        let bundle = json::read(bundle).ok()?;
        text(&bundle, "mediaType")?
            .starts_with(BUNDLE)
            .then_some(())?;
        if let Some(of) = bundle.get("messageSignature") {
            // Over the bytes themselves: what they hash to is what is known
            // of them here, and what the bundle says of them is not asked.
            let signature = signature(text(of, "signature")?)?;
            return self.0.verify_prehash(digest.as_bytes(), &signature).ok();
        }
        let envelope = bundle.get("dsseEnvelope")?;
        let kind = text(envelope, "payloadType")?;
        let payload = b64::decode(text(envelope, "payload")?)?;
        // One signature of the key is enough, beside any of others.
        let signed = envelope.get("signatures")?.as_list()?.iter().any(|it| {
            let signature = text(it, "sig").and_then(signature);
            signature.is_some_and(|it| self.0.verify(&encoded(kind, &payload), &it).is_ok())
        });
        // Only what was signed is read, and it has to be of this release.
        (signed && kind == STATEMENT).then_some(())?;
        let statement = json::read(&payload).ok()?;
        let says = (
            text(&statement, "_type")?,
            text(&statement, "predicateType")?,
        );
        (says == (TYPE, SIGNS)).then_some(())?;
        let subjects = statement.get("subject")?.as_list()?;
        let [subject] = subjects else { return None };
        let named = text(subject.get("digest")?, "sha256")?;
        (named == digest.hex()).then_some(())
    }
}

/// Whether `bundle` says it is one of the version that is published beside a
/// release: a registry is told that version of every signature.
pub(super) fn is_published_as(bundle: &[u8], kind: &str) -> bool {
    let read = (bundle.len() <= MAX_BUNDLE_BYTES).then(|| json::read(bundle).ok());
    read.flatten()
        .is_some_and(|bundle| text(&bundle, "mediaType") == Some(kind))
}

fn text<'a>(value: &'a Value, member: &str) -> Option<&'a str> {
    value.get(member)?.as_text()
}

fn signature(text: &str) -> Option<Signature> {
    Signature::from_der(&b64::decode(text)?).ok()
}

/// What an envelope's signature is over (DSSE's pre-authentication
/// encoding): its kind and its payload, each behind its length.
fn encoded(kind: &str, payload: &[u8]) -> Vec<u8> {
    let head = format!("DSSEv1 {} {kind} {} ", kind.len(), payload.len());
    [head.as_bytes(), payload].concat()
}

#[cfg(test)]
pub(crate) mod tests {
    use p256::ecdsa::SigningKey;
    use p256::ecdsa::signature::Signer as _;
    use p256::ecdsa::signature::hazmat::PrehashSigner as _;

    use super::*;

    fn signing(seed: u8) -> SigningKey {
        SigningKey::from_slice(&[seed; 32]).unwrap()
    }

    fn pem(key: &SigningKey) -> String {
        let point = key.verifying_key().to_sec1_point(false);
        let der = [&SPKI[..], point.as_bytes()].concat();
        format!(
            "-----BEGIN PUBLIC KEY-----\n{}\n-----END PUBLIC KEY-----\n",
            b64::encode(&der)
        )
    }

    /// A bundle over the bytes that hash to `digest`.
    pub(crate) fn over_bytes(seed: u8, digest: Digest) -> String {
        let signature: Signature = signing(seed).sign_prehash(digest.as_bytes()).unwrap();
        format!(
            r#"{{"mediaType":"{BUNDLE}.v0.3+json","messageSignature":{{"signature":"{}"}}}}"#,
            b64::encode(signature.to_der().as_bytes())
        )
    }

    fn over_statement(seed: u8, kind: &str, statement: &str) -> String {
        let signature: Signature = signing(seed).sign(&encoded(kind, statement.as_bytes()));
        format!(
            r#"{{"mediaType":"{BUNDLE}.v0.3+json","dsseEnvelope":{{"payloadType":"{kind}",
                "payload":"{}","signatures":[{{"sig":"{}"}}]}}}}"#,
            b64::encode(statement.as_bytes()),
            b64::encode(signature.to_der().as_bytes())
        )
    }

    /// The public key of that number, as a namespace names it.
    pub(crate) fn signer(seed: u8) -> String {
        pem(&signing(seed))
    }

    #[test]
    fn a_release_is_signed_by_the_key_its_namespace_is_held_to_or_not_at_all() {
        let signer = Signer::parse(&signer(7)).unwrap();
        let (digest, other) = (Digest::of(b"manifest"), Digest::of(b"another"));
        let states = |kind: &str, what: &str, digest: Digest| {
            format!(
                r#"{{"_type":"{kind}","predicateType":"{what}","predicate":{{}},
                    "subject":[{{"digest":{{"sha256":"{}"}}}}]}}"#,
                digest.hex()
            )
        };
        let says = |digest| states(TYPE, SIGNS, digest);
        let twice = says(digest).replace(
            "[{",
            &format!(r#"[{{"digest":{{"sha256":"{}"}}}},{{"#, other.hex()),
        );
        for good in [
            over_bytes(7, digest),
            over_statement(7, STATEMENT, &says(digest)),
        ] {
            assert_eq!(signer.verify(good.as_bytes(), digest), Ok(()));
        }
        let certificate = format!(
            r#"{{"mediaType":"{BUNDLE}.v0.3+json","verificationMaterial":{{"certificate":{{"rawBytes":""}}}}}}"#
        );
        let build = states(TYPE, "https://slsa.dev/provenance/v1", digest);
        let scan = states(
            TYPE,
            "https://cosign.sigstore.dev/attestation/vuln/v1",
            digest,
        );
        let untyped = states("https://example.org/Statement", SIGNS, digest);
        let silent = says(digest).replace("predicateType", "predicate_type");
        for (label, wrong) in [
            ("another key's", over_bytes(8, digest)),
            ("another release's", over_bytes(7, other)),
            (
                "another key's statement",
                over_statement(8, STATEMENT, &says(digest)),
            ),
            (
                "a statement of another release",
                over_statement(7, STATEMENT, &says(other)),
            ),
            (
                "a statement of two releases",
                over_statement(7, STATEMENT, &twice),
            ),
            (
                "a payload of another kind",
                over_statement(7, "text/plain", &says(digest)),
            ),
            (
                "a statement of nothing",
                over_statement(7, STATEMENT, r#"{"subject":[]}"#),
            ),
            // The same key's, of this very release, that sign nothing.
            ("how it was built", over_statement(7, STATEMENT, &build)),
            ("what a scan found", over_statement(7, STATEMENT, &scan)),
            (
                "a statement of another type",
                over_statement(7, STATEMENT, &untyped),
            ),
            (
                "one that says not what it is",
                over_statement(7, STATEMENT, &silent),
            ),
            ("a certificate alone", certificate),
            (
                "no bundle's media type",
                over_bytes(7, digest).replace(BUNDLE, "application/json"),
            ),
            ("nothing", String::new()),
            ("an empty object", "{}".to_owned()),
        ] {
            let refused = signer.verify(wrong.as_bytes(), digest) == Err(NOT_SIGNED);
            assert!(refused, "{label}");
        }
    }

    #[test]
    fn a_signer_is_a_key_and_nothing_else() {
        assert!(Signer::parse(&signer(7)).is_ok());
        let ed25519 = "-----BEGIN PUBLIC KEY-----\nMCowBQYDK2VwAyEAGb9ECWmEzf6FQbrBZ9w7lshQhqowtrbLDFw4rXAxZuE=\n-----END PUBLIC KEY-----";
        let empty = "-----BEGIN PUBLIC KEY-----\n-----END PUBLIC KEY-----";
        for wrong in ["", "a key", ed25519, empty] {
            assert_eq!(Signer::parse(wrong), Err(SIGNER_INVALID));
        }
    }
}
