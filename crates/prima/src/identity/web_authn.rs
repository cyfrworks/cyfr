// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A passkey as its authenticator made it (WebAuthn §7.1), and its assertion
//! (§7.2), each held to the one challenge, origin and relying party it was
//! asked for.

use crate::digest::{Digest, encode_hex};
use crate::identity::grammar::{Fields, Home, encoded, some_bytes};
use crate::identity::{Key, MAX_CREDENTIAL_ID_BYTES, Verifier};
use crate::json::{self, Value, object};
use crate::secret::eq_ct;

/// The most bytes one part of an assertion, or of a registration, spans.
const MAX_PART_BYTES: usize = 16_384;

/// The bytes authenticator data has before anything that may be left out:
/// the relying party's hash, the flags and the counter.
const FIXED_BYTES: usize = 37;
const USER_PRESENT: u8 = 0x01;
const USER_VERIFIED: u8 = 0x04;
const ATTESTED: u8 = 0x40;
const EXTENDED: u8 = 0x80;

/// The bytes that say which maker's an authenticator is.
const AAGUID_BYTES: usize = 16;

/// What is around the two coordinates of a P-256 key for ECDSA with SHA-256,
/// as an authenticator writes one (CTAP 2.1 §6: CBOR in its one canonical
/// form): {1: 2, 3: -7, -1: 1, -2: x, -3: y}.
const BEFORE_X: [u8; 10] = [0xa5, 0x01, 0x02, 0x03, 0x26, 0x20, 0x01, 0x21, 0x58, 0x20];
const BEFORE_Y: [u8; 3] = [0x22, 0x58, 0x20];

/// How deep a claim of an attestation is read into.
const MAX_DEPTH: usize = 8;

/// What a passkey answered a challenge with.
#[derive(Clone, PartialEq, Eq)]
pub struct Assertion {
    pub authenticator_data: Vec<u8>,
    pub client_data: Vec<u8>,
    pub signature: Vec<u8>,
}

impl std::fmt::Debug for Assertion {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "an assertion of {} bytes", self.signature.len())
    }
}

/// Why an assertion is not one of its key over its challenge, by the first
/// check that fails.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unasserted {
    Malformed,
    WrongType,
    WrongChallenge,
    WrongOrigin,
    CrossOrigin,
    WrongRp,
    UserNotPresent,
    UserNotVerified,
    BadSignature,
}

impl Unasserted {
    pub const fn name(self) -> &'static str {
        match self {
            Self::Malformed => "malformed",
            Self::WrongType => "wrong_type",
            Self::WrongChallenge => "wrong_challenge",
            Self::WrongOrigin => "wrong_origin",
            Self::CrossOrigin => "cross_origin",
            Self::WrongRp => "wrong_rp",
            Self::UserNotPresent => "user_not_present",
            Self::UserNotVerified => "user_not_verified",
            Self::BadSignature => "bad_signature",
        }
    }
}

/// Whether `client_data` says that a passkey was asked at `origin`, for what
/// `asked` names, over `challenge`.
fn is_said(
    client_data: &[u8],
    asked: &str,
    challenge: &[u8],
    origin: &Home,
) -> Result<(), Unasserted> {
    let client = json::read(client_data)
        .ok()
        .filter(|client| client.as_object().is_some())
        .ok_or(Unasserted::Malformed)?;
    let said = |name: &str| client.get(name).and_then(Value::as_text).unwrap_or("");
    let expected = crate::b64::encode_url(challenge);
    if said("type") != asked {
        return Err(Unasserted::WrongType);
    }
    if !eq_ct(said("challenge").as_bytes(), expected.as_bytes()) {
        return Err(Unasserted::WrongChallenge);
    }
    if said("origin") != origin.as_str() {
        return Err(Unasserted::WrongOrigin);
    }
    if client.get("crossOrigin").and_then(Value::as_bool) == Some(true) {
        return Err(Unasserted::CrossOrigin);
    }
    Ok(())
}

/// The flags of authenticator `data` that is `origin`'s, where its person was
/// there and verified.
fn flags(data: &[u8], origin: &Home) -> Result<u8, Unasserted> {
    let (Some((rp, rest)), true) = (data.split_first_chunk::<32>(), data.len() >= FIXED_BYTES)
    else {
        return Err(Unasserted::Malformed);
    };
    if !eq_ct(rp, Digest::of(origin.host().as_bytes()).as_bytes()) {
        return Err(Unasserted::WrongRp);
    }
    let flags = rest.first().copied().unwrap_or_default();
    if flags & USER_PRESENT == 0 {
        return Err(Unasserted::UserNotPresent);
    }
    if flags & USER_VERIFIED == 0 {
        return Err(Unasserted::UserNotVerified);
    }
    Ok(flags)
}

pub(crate) const PARTS: [&str; 3] = ["authenticator_data", "client_data", "signature"];

pub(crate) fn part(value: &Value) -> Option<Vec<u8>> {
    some_bytes(value, MAX_PART_BYTES)
}

impl Assertion {
    /// The assertion an entry's `sig` holds.
    pub(crate) fn read(value: &Value) -> Option<Self> {
        let fields = Fields::of(value, "sig").ok()?;
        fields.only(&PARTS, &[]).ok()?;
        Some(Self {
            authenticator_data: part(fields.get("authenticator_data")?)?,
            client_data: part(fields.get("client_data")?)?,
            signature: part(fields.get("signature")?)?,
        })
    }

    pub(crate) fn to_json(&self) -> Value {
        object([
            ("authenticator_data", encoded(&self.authenticator_data)),
            ("client_data", encoded(&self.client_data)),
            ("signature", encoded(&self.signature)),
        ])
    }

    /// Whether it says that it was made over `challenge`. That a passkey made it
    /// at all is not said by that.
    pub(crate) fn is_over(&self, challenge: &Digest) -> bool {
        let client = json::read(&self.client_data).ok();
        let said = client
            .as_ref()
            .and_then(|it| it.get("challenge")?.as_text());
        said == Some(&crate::b64::encode_url(challenge.as_bytes()))
    }

    /// Whether `point`'s passkey made this at `origin`, over `challenge`,
    /// with its person present and verified.
    pub fn verify(
        &self,
        point: &[u8; 65],
        challenge: &Digest,
        origin: &Home,
        verifier: &dyn Verifier,
    ) -> Result<(), Unasserted> {
        is_said(
            &self.client_data,
            "webauthn.get",
            challenge.as_bytes(),
            origin,
        )?;
        let data = &self.authenticator_data;
        flags(data, origin)?;
        let client = Digest::of(&self.client_data);
        let message = [data.as_slice(), client.as_bytes()].concat();
        if verifier.es256(point, &message, &self.signature) {
            Ok(())
        } else {
            Err(Unasserted::BadSignature)
        }
    }
}

/// A passkey that was just made, as the platform hands it over.
#[derive(Clone, PartialEq, Eq)]
pub struct Registration {
    pub credential_id: Vec<u8>,
    /// The attestation object. What it claims of who made the authenticator is
    /// not judged.
    pub attestation: Vec<u8>,
    pub client_data: Vec<u8>,
}

impl std::fmt::Debug for Registration {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "a registration of {} bytes", self.attestation.len())
    }
}

/// A passkey that was just made, as an account lists it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Registered {
    pub key: Key,
    /// Which maker's authenticator it is in, where that says so.
    pub aaguid: Option<String>,
}

/// Why a registration is none of its challenge, by the first check that fails.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unregistered {
    /// What an assertion is refused for as well.
    Asked(Unasserted),
    /// It has no credential.
    NoCredential,
    /// It is of another credential than it is handed over as.
    OtherCredential,
    /// Its key is none of ES256 in the form authenticators write.
    WrongKey,
    /// Its key is a point that is not on the curve, by which nobody could ever
    /// sign.
    OffCurve,
}

impl Unregistered {
    pub const fn name(self) -> &'static str {
        match self {
            Self::Asked(why) => why.name(),
            Self::NoCredential => "no_credential",
            Self::OtherCredential => "other_credential",
            Self::WrongKey => "wrong_key",
            Self::OffCurve => "off_curve",
        }
    }
}

impl From<Unasserted> for Unregistered {
    fn from(why: Unasserted) -> Self {
        Self::Asked(why)
    }
}

/// What is left of `bytes` after the one item of CBOR they begin with, its
/// lengths all said before what they are of, as an authenticator writes them.
fn past(bytes: &[u8], depth: usize) -> Option<&[u8]> {
    let (major, length, rest) = head(bytes)?;
    let items = match major {
        // Two kinds of integers, and what is neither text nor a list.
        0 | 1 | 7 => return Some(rest),
        2 | 3 => return rest.get(usize::try_from(length).ok()?..),
        4 | 6 => {
            if major == 6 {
                1
            } else {
                length
            }
        }
        _ => length.checked_mul(2)?,
    };
    let depth = depth.checked_sub(1)?;
    (0..items).try_fold(rest, |rest, _| past(rest, depth))
}

/// The kind of the item that `bytes` begin with, the number beside it, and
/// what comes after both.
fn head(bytes: &[u8]) -> Option<(u8, u64, &[u8])> {
    let (first, rest) = bytes.split_first()?;
    let (major, low) = (first >> 5, first & 31);
    let size = match low {
        0..24 => return Some((major, low.into(), rest)),
        24 => 1,
        25 => 2,
        26 => 4,
        27 => 8,
        _ => return None,
    };
    let (number, rest) = rest.split_at_checked(size)?;
    let number = number
        .iter()
        .fold(0, |all, byte| all << 8 | u64::from(*byte));
    Some((major, number, rest))
}

/// The bytes of the text or the byte string (of the kind `major`) that `bytes`
/// begin with, and what comes after it.
fn string(bytes: &[u8], major: u8) -> Option<(&[u8], &[u8])> {
    let (_, length, rest) = head(bytes).filter(|(kind, _, _)| *kind == major)?;
    rest.split_at_checked(usize::try_from(length).ok()?)
}

/// The authenticator data of an attestation object, which is one map and
/// nothing after it.
fn authenticator_data(attestation: &[u8]) -> Option<&[u8]> {
    let (_, members, mut rest) = head(attestation).filter(|(kind, _, _)| *kind == 5)?;
    let mut found = None;
    for _ in 0..members {
        let (name, value) = string(rest, 3)?;
        rest = past(value, MAX_DEPTH)?;
        if name == b"authData" {
            let (data, _) = string(value, 2)?;
            if found.replace(data).is_some() {
                return None;
            }
        }
    }
    found.filter(|_| rest.is_empty())
}

/// A maker's number as a UUID, or none for the zeros of one that is not said.
fn maker(aaguid: &[u8; AAGUID_BYTES]) -> Option<String> {
    let hex = encode_hex(aaguid);
    let groups = [
        &hex[..8],
        &hex[8..12],
        &hex[12..16],
        &hex[16..20],
        &hex[20..],
    ];
    (*aaguid != [0; AAGUID_BYTES]).then(|| groups.join("-"))
}

impl Registration {
    /// The passkey this says was made at `origin`, over `challenge`, with its
    /// person present and verified. Nothing is signed by it: that the platform
    /// handed it over is all that stands for it. `is_point` says whether an
    /// uncompressed point is one of P-256, by the caller's curve.
    pub fn verify(
        &self,
        challenge: &[u8; 32],
        origin: &Home,
        is_point: impl FnOnce(&[u8; 65]) -> bool,
    ) -> Result<Registered, Unregistered> {
        let parts = [&self.attestation, &self.client_data];
        if parts.iter().any(|part| part.len() > MAX_PART_BYTES) {
            return Err(Unasserted::Malformed.into());
        }
        is_said(&self.client_data, "webauthn.create", challenge, origin)?;
        let data = authenticator_data(&self.attestation).ok_or(Unasserted::Malformed)?;
        let flags = flags(data, origin)?;
        if flags & ATTESTED == 0 {
            return Err(Unregistered::NoCredential);
        }
        let rest = &data[FIXED_BYTES..];
        let (aaguid, rest) = rest.split_first_chunk().ok_or(Unregistered::NoCredential)?;
        let (length, rest) = rest.split_first_chunk().ok_or(Unregistered::NoCredential)?;
        let length = usize::from(u16::from_be_bytes(*length));
        let (id, key) = rest
            .split_at_checked(length)
            .filter(|(id, _)| (1..=MAX_CREDENTIAL_ID_BYTES).contains(&id.len()))
            .ok_or(Unregistered::NoCredential)?;
        if id != self.credential_id {
            return Err(Unregistered::OtherCredential);
        }
        let (point, rest) = point(key).ok_or(Unregistered::WrongKey)?;
        // Extensions come last, where there are any.
        let after = match flags & EXTENDED {
            0 => Some(rest),
            _ => past(rest, MAX_DEPTH),
        };
        if after != Some(&[]) {
            return Err(Unasserted::Malformed.into());
        }
        if !is_point(&point) {
            return Err(Unregistered::OffCurve);
        }
        Ok(Registered {
            key: Key {
                point,
                credential_id: id.to_vec(),
            },
            aaguid: maker(aaguid),
        })
    }
}

/// The uncompressed point (SEC 1 §2.3.3) of the key that `bytes` begin with,
/// and what comes after it.
fn point(bytes: &[u8]) -> Option<([u8; 65], &[u8])> {
    let (x, rest) = bytes.strip_prefix(&BEFORE_X)?.split_first_chunk::<32>()?;
    let (y, rest) = rest.strip_prefix(&BEFORE_Y)?.split_first_chunk::<32>()?;
    let mut point = [4; 65];
    point[1..33].copy_from_slice(x);
    point[33..].copy_from_slice(y);
    Some((point, rest))
}

/// The registrations of `sign_up.json`.
#[cfg(test)]
mod tests {
    use super::*;
    use crate::b64;
    use crate::testkit::{own_vectors, text};

    type Json = serde_json::Value;

    fn bytes(json: &Json) -> Vec<u8> {
        b64::decode_url(text(json)).unwrap()
    }

    fn is_point(point: &[u8; 65]) -> bool {
        p256::PublicKey::from_sec1_bytes(point).is_ok()
    }

    fn registration(case: &Json) -> Registration {
        Registration {
            credential_id: bytes(&case["credential_id"]),
            attestation: bytes(&case["attestation"]),
            client_data: bytes(&case["client_data"]),
        }
    }

    #[test]
    fn a_passkey_just_made_is_its_challenges_or_none() {
        let vectors = own_vectors("sign_up");
        let asked = vectors.section("registration");
        let challenge = bytes(&asked["challenge"]).try_into().unwrap();
        let origin = Home::parse(text(vectors.section("directory"))).unwrap();
        let taken = vectors.cases("registrations");
        assert_eq!(taken.len(), 5);
        for case in taken.iter().chain([asked]) {
            let made = registration(case).verify(&challenge, &origin, is_point);
            let made = made.unwrap_or_else(|why| panic!("{}: {why:?}", case["name"]));
            let result = &case["result"];
            assert_eq!(made.key.point.to_vec(), bytes(&result["pub"]));
            assert_eq!(made.key.credential_id, bytes(&result["credential_id"]));
            assert_eq!(made.aaguid.as_deref(), result["aaguid"].as_str());
        }
        let refused = vectors.cases("refused");
        assert_eq!(refused.len(), 33);
        for case in refused {
            let why = registration(case).verify(&challenge, &origin, is_point);
            let why = why.map_err(Unregistered::name);
            assert_eq!(why, Err(text(&case["error"])), "{}", case["name"]);
        }
        // A part of a size that nobody is handed, and another number.
        let whole = registration(asked);
        let mut large = whole.clone();
        large.attestation.resize(MAX_PART_BYTES + 1, 0);
        let malformed = Err(Unregistered::Asked(Unasserted::Malformed));
        assert_eq!(large.verify(&challenge, &origin, is_point), malformed);
        let wrong = Err(Unregistered::Asked(Unasserted::WrongChallenge));
        assert_eq!(whole.verify(&[0; 32], &origin, is_point), wrong);
    }

    /// Cut anywhere, or with any one bit changed, it is none, or the same but for
    /// what nobody judges.
    #[test]
    fn a_registration_that_is_cut_or_changed_is_no_other_key() {
        let vectors = own_vectors("sign_up");
        let asked = vectors.section("registration");
        let challenge = bytes(&asked["challenge"]).try_into().unwrap();
        let origin = Home::parse(text(vectors.section("directory"))).unwrap();
        let whole = registration(asked);
        let made = whole.verify(&challenge, &origin, is_point).unwrap();
        for at in 0..whole.attestation.len() {
            let mut cut = whole.clone();
            cut.attestation.truncate(at);
            assert!(
                cut.verify(&challenge, &origin, is_point).is_err(),
                "cut at {at}"
            );
            for bit in 0..8 {
                let mut changed = whole.clone();
                changed.attestation[at] ^= 1 << bit;
                let Ok(other) = changed.verify(&challenge, &origin, is_point) else {
                    continue;
                };
                assert_eq!(other.key, made.key, "{at}");
            }
        }
    }

    #[test]
    fn what_is_said_of_one_says_nothing_it_holds() {
        let vectors = own_vectors("sign_up");
        let whole = registration(vectors.section("registration"));
        let said = format!("{whole:?}");
        let bytes = whole.attestation.len();
        assert_eq!(said, format!("a registration of {bytes} bytes"));
    }
}
