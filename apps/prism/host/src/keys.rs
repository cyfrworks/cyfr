// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The device key, and the two ways it signs, kept apart by type.
//!
//! **Unattended**, to prove the key or to sign in at a home: `Unattended`
//! holds a parsed challenge or a parsed sign-in request, and nothing else fits.
//!
//! **Attended**, to confirm one change: `sign_confirmation` takes an
//! `Attended`, which only a person's presence makes. It names one card at
//! one revision by one record's digest, cannot be copied, lasts 30 s and is
//! gone once it is used.
//!
//! The key stores and the prompts are `prism-platform`'s, behind `Holder`
//! and `Presence`. What signs is here for all of them: a `Seed` is opened by
//! its store, signs once, and is overwritten.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use ed25519_dalek::{Signer as _, SigningKey};
use prima::CardId;
use prima::confirm::Record;
use prima::device::came::Came;
use prima::device::hello;
use prima::digest::Digest;
use prima::identity::Key;
use prima::identity::grammar::Home;
use prima::identity::sign_in::{DeviceAnswer, Purpose, Request, fragment, parse_fragment};
use prima::task::BoxFuture;
use prima::words::quoted;
use zeroize::Zeroizing;

/// How the seed is kept at rest, as a home is told.
pub use prima::device::wire::Holder as HolderKind;

use crate::outside::{Draw, Millis, Steady};
use crate::proof::ProofRequest;
use crate::signin::Attempt;

/// How long a person's presence lasts for the one card it was given for.
pub const ATTENDED_MS: Millis = 30_000;

/// The public half of an Ed25519 key.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PublicKey(pub [u8; 32]);

impl PublicKey {
    /// The key's name (`identity.json`).
    pub fn kid(&self) -> Digest {
        Key::Device { public: self.0 }.kid()
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub struct Signature(pub [u8; 64]);

impl std::fmt::Debug for Signature {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("a signature")
    }
}

/// A key's seed, open: as its store opened it to sign with, or as it was
/// drawn and is to be sealed. It is overwritten as it is dropped, and gone
/// once it has signed.
///
/// ```compile_fail
/// fn twice(seed: prism_host::keys::Seed) {
///     drop((seed.sign(b"one"), seed.sign(b"two")));
/// }
/// ```
pub struct Seed(Zeroizing<[u8; 32]>);

impl Seed {
    pub fn new(seed: Zeroizing<[u8; 32]>) -> Self {
        Self(seed)
    }

    pub fn drawn(draw: &dyn Draw) -> Self {
        let mut seed = Zeroizing::new([0; 32]);
        draw.fill(&mut *seed);
        Self(seed)
    }

    /// What its store seals.
    pub fn bytes(&self) -> &[u8; 32] {
        &self.0
    }

    pub fn key(&self) -> PublicKey {
        PublicKey(SigningKey::from_bytes(&self.0).verifying_key().to_bytes())
    }

    pub fn sign(self, message: &[u8]) -> Signature {
        Signature(SigningKey::from_bytes(&self.0).sign(message).to_bytes())
    }
}

/// More of the stack than any store's work with a seed takes.
const STACK_BYTES: usize = 65_536;

/// What `work` comes to, which is a store's with a seed. A value that is moved
/// or set down leaves itself behind on this thread's stack, where nobody owns
/// it any more: all that is there is overwritten as the store is done.
pub(crate) fn leaving_no_seed<T>(work: impl FnOnce() -> T) -> T {
    #[inline(never)]
    fn apart<T>(work: impl FnOnce() -> T) -> T {
        work()
    }
    let done = apart(work);
    zeroize::zeroize_stack::<STACK_BYTES>();
    done
}

/// Why a holder did not do what it was asked.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HolderError {
    Absent,
    /// Nobody is signed in to the account the key is of.
    SignedOut,
    /// The device is locked or suspended, or its state is not known.
    Locked,
    /// The presence was given for another card, another revision or another
    /// record.
    OtherRecord,
    /// The presence is older than `ATTENDED_MS`.
    PresenceExpired,
    /// The decision the presence was given for is over.
    Cancelled,
    /// The key store has no hardware the platform is held to, or failed.
    Unavailable,
}

/// What is signed with nobody there.
#[derive(Debug, Clone, Copy)]
pub enum Unattended<'a> {
    /// To have a certificate, or to unlock or lock a session.
    Proof(&'a ProofRequest),
    /// To sign in at a home.
    SignIn(&'a SignInRequest),
    /// To see whether the key opens. Nobody is shown the signature.
    Trial,
}

impl Unattended<'_> {
    /// The bytes the key signs.
    pub fn message(&self) -> Vec<u8> {
        match self {
            Self::Proof(request) => request.message(),
            Self::SignIn(request) => hello::signing_bytes(&request.0, &request.1).into_bytes(),
            Self::Trial => b"cyfr-device-key-trial".to_vec(),
        }
    }
}

/// A home's request to sign in there, and no request for anything else, with how
/// the device came that is asked.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SignInRequest(Request, Came);

impl SignInRequest {
    /// `request`, where `home` asks it. One to confirm a change is none, so no
    /// path that signs with nobody there can sign one.
    pub fn of(request: Request, home: &Home, came: Came) -> Option<Self> {
        let is_its = request.audience == *home;
        match request.purpose {
            Purpose::SignIn => is_its.then_some(Self(request, came)),
            Purpose::Confirm { .. } | Purpose::LetIn { .. } => None,
        }
    }

    pub fn answer(&self, key: &PublicKey, signature: &Signature) -> DeviceAnswer {
        answered(&self.0, key, signature)
    }
}

fn answered(request: &Request, key: &PublicKey, signature: &Signature) -> DeviceAnswer {
    DeviceAnswer {
        challenge: request.challenge,
        kid: key.kid(),
        signature: signature.0,
    }
}

/// The change a card asks its person to sign: its record, and the request
/// that names it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ConfirmRecord {
    request: Request,
    record: Box<Record>,
}

impl ConfirmRecord {
    /// What a card's `signing` holds, asked by `home` and of it.
    pub fn read(signing: &str, home: &Home) -> Option<Self> {
        let request = Request::read(&parse_fragment(signing).ok()?).ok()?;
        let Purpose::Confirm {
            record: Some(record),
            ..
        } = &request.purpose
        else {
            return None;
        };
        let record = record.clone();
        let asks = request.audience == *home && record.home == *home;
        asks.then_some(Self { request, record })
    }

    /// The digest of the record its person was shown.
    pub fn digest(&self) -> Digest {
        self.record.digest()
    }

    /// The bytes the key signs.
    pub fn message(&self) -> Vec<u8> {
        self.request.digest().as_bytes().to_vec()
    }

    /// What `system.settle` carries as `signed`.
    pub fn signed(&self, key: &PublicKey, signature: &Signature) -> String {
        fragment(&answered(&self.request, key, signature).to_json())
    }
}

/// Whether the decision a presence is asked for still stands. The decision
/// holds one, and it falls when the decision is dropped.
#[derive(Debug)]
pub(crate) struct Standing(Arc<AtomicBool>);

impl Standing {
    pub(crate) fn new() -> Self {
        Self(Arc::new(AtomicBool::new(true)))
    }

    fn seen(&self) -> Arc<AtomicBool> {
        self.0.clone()
    }
}

impl Drop for Standing {
    fn drop(&mut self) {
        self.0.store(false, Ordering::Release);
    }
}

/// What a prompt says it is for, and what the presence it brings is good
/// for.
#[derive(Debug)]
pub struct CardFace {
    /// The pending decision it is asked for.
    pub decision: u64,
    /// The card's title, as its home wrote it.
    pub title: String,
    card: CardId,
    revision: u64,
    record: Digest,
    stands: Arc<AtomicBool>,
}

impl CardFace {
    pub(crate) fn new(
        decision: u64,
        title: &str,
        (card, revision): (CardId, u64),
        record: Digest,
        standing: &Standing,
    ) -> Self {
        Self {
            decision,
            title: title.to_owned(),
            card,
            revision,
            record,
            stands: standing.seen(),
        }
    }

    /// What the system's own prompt calls the card, among words of its own.
    pub fn called(&self) -> String {
        quoted(&self.title)
    }
}

/// A person was there for one card. It is neither copied nor cloned, and
/// `spend` takes it.
///
/// ```compile_fail
/// fn twice(attended: prism_host::keys::Attended) {
///     drop((attended.clone(), attended));
/// }
/// ```
#[derive(Debug)]
pub struct Attended {
    card: CardId,
    revision: u64,
    record: Digest,
    until: Steady,
    stands: Arc<AtomicBool>,
}

impl Attended {
    /// The person answered the prompt that showed `face` at `now`, by the
    /// clock the host has too. Only a `Presence` says so.
    pub fn granted(face: &CardFace, now: Steady) -> Self {
        Self {
            card: face.card,
            revision: face.revision,
            record: face.record,
            until: now.saturating_add(ATTENDED_MS),
            stands: face.stands.clone(),
        }
    }

    /// The card and the revision it was given for.
    pub(crate) fn is_for(&self, card: CardId, revision: u64) -> bool {
        self.card == card && self.revision == revision
    }

    /// Uses it for `record` at `now`. A decision is signed for once, however
    /// many presences came of its prompt: the first to be used ends it.
    pub(crate) fn spend(&self, record: &ConfirmRecord, now: Steady) -> Result<(), HolderError> {
        if now >= self.until {
            return Err(HolderError::PresenceExpired);
        }
        if self.record != record.digest() {
            return Err(HolderError::OtherRecord);
        }
        if self.stands.swap(false, Ordering::AcqRel) {
            Ok(())
        } else {
            Err(HolderError::Cancelled)
        }
    }
}

/// Where the device's seed is kept. An implementation opens it for one
/// signature (`Seed`), and only while the device is unlocked as
/// `lock::LockWatch` says at that moment. It keeps none open, so there is
/// none to overwrite at a lock. It is asked while the host's state is held,
/// and never waits for a person: a store that would ask one something is
/// `HolderError::Unavailable`.
pub trait Holder: Send + Sync {
    fn kind(&self) -> HolderKind;
    /// The device's own key, whether or not the device is locked.
    fn key(&self) -> Option<PublicKey>;
    /// Makes a fresh key for `attempt`, beside the device's own if it has
    /// one.
    fn create_pending(&self, attempt: &Attempt) -> Result<PublicKey, HolderError>;
    /// Puts the pending key, which the account's log lists, in the place of
    /// the device's own.
    fn adopt(&self) -> Result<(), HolderError>;
    /// Destroys the pending key, and never the device's own. It is pending no
    /// more, whether or not that can be done by now.
    fn destroy_pending(&self) -> Result<(), HolderError>;
    /// Destroys the device's own key, for its person who has the account
    /// forgotten here. One that cannot be destroyed is the device's still, to
    /// be destroyed again.
    fn destroy_device(&self) -> Result<(), HolderError>;
    /// Has the device be without its own key, whether or not that can be
    /// destroyed by now. Only that it is of use to nobody is a reason to: its account's
    /// log lists it no more, or it does not open and its person has all removed.
    fn disown_device(&self) {
        let _ = self.destroy_device();
    }
    /// Destroys what is left of keys that were let go while what keeps them was
    /// locked, as far as it is open now. A store that is never locked has none.
    fn clears(&self) {}
    /// Has the system's own window ask the person to open what keeps the key,
    /// where that is locked apart from the device
    /// (`lock::DeviceState::KeyLocked`). It waits for nobody.
    fn asks_to_open(&self) {}
    /// Signs what `lock::Keys` admits, and is called by nothing else.
    fn sign_unattended(&self, what: Unattended<'_>) -> Result<Signature, HolderError>;
    /// Signs `record` for the person who was there for it. `lock::Keys` has
    /// held the presence to its record and its time, and spent it.
    fn sign_confirmation(
        &self,
        attended: Attended,
        record: &ConfirmRecord,
    ) -> Result<Signature, HolderError>;
}

/// How a device can tell that its person is there.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PresenceKind {
    Biometric,
    DeviceCredential,
    None,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PresenceError {
    Cancelled,
    Failed,
    LockedOut,
    Unavailable,
}

/// Asks the person to show that they are there, in the system's own prompt.
pub trait Presence: Send + Sync {
    fn available(&self) -> PresenceKind;
    /// Puts the prompt up as it is first polled. Dropped before the person
    /// has answered, it takes its prompt away: the decision is over.
    fn confirm<'a>(&'a self, face: &'a CardFace) -> BoxFuture<'a, Result<Attended, PresenceError>>;
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::lock::DeviceState;
    use crate::outside::Clock as _;
    use crate::testkit::FakePresence;
    use crate::testkit::{
        FakeClock, FakeHolder, FakeLockWatch, confirm_signing, signed_in, wait_for,
    };
    use prima::link::PeerKey;
    use prima::testkit::{text, vectors};

    fn home() -> Home {
        Home::parse("https://alice.example").unwrap()
    }

    fn face(record: &ConfirmRecord, standing: &Standing) -> CardFace {
        let card = CardId::mint(1, [1; 10]);
        CardFace::new(
            1,
            "Store this credential",
            (card, 0),
            record.digest(),
            standing,
        )
    }

    /// What a store opened, and the key that is made of it to sign, are
    /// overwritten as they are let go of. That a seed signs once is the
    /// compiler's to hold (`Seed`).
    #[test]
    fn a_seed_does_not_outlive_its_signature() {
        fn is_overwritten<T: zeroize::ZeroizeOnDrop>(_: &T) {}
        let seed = Seed::new(Zeroizing::new([3; 32]));
        is_overwritten(&seed.0);
        is_overwritten(&SigningKey::from_bytes(seed.bytes()));
        let key = ed25519_dalek::VerifyingKey::from_bytes(&seed.key().0).unwrap();
        let signature = ed25519_dalek::Signature::from_bytes(&seed.sign(b"message").0);
        assert!(key.verify_strict(b"message", &signature).is_ok());
    }

    #[test]
    fn a_sign_in_request_is_no_confirmation() {
        let vectors = vectors("sign_in");
        let requests = vectors.section("requests");
        let request = |name: &str| {
            let request = requests[name]["request"].to_string();
            Request::read(&prima::json::read(request.as_bytes()).unwrap()).unwrap()
        };
        let came = Came::to(&home(), None, 1).unwrap();
        let of = |name, home: &Home| SignInRequest::of(request(name), home, came);
        assert!(of("sign_in", &home()).is_some());
        for name in ["confirm", "let_in"] {
            assert_eq!(of(name, &home()), None, "{name}");
        }
        let elsewhere = Home::parse("https://bob.example").unwrap();
        assert_eq!(of("sign_in", &elsewhere), None);
    }

    /// Signed here, each is the answer the vectors pin.
    #[test]
    fn a_hello_is_signed_with_how_the_device_came() {
        let seed = vectors("sign_in");
        let seed = text(&seed.section("keys")["device_1"]["seed"]);
        let seed = prima::b64::decode_url(seed).unwrap().try_into().unwrap();
        let holder = FakeHolder::of_seed(seed);
        let hellos = vectors("device");
        let value = |json: &serde_json::Value| prima::json::read(json.to_string().as_bytes());
        for name in ["domain", "link"] {
            let case = &hellos.section("hellos")[name];
            let request = Request::read(&value(&case["request"]).unwrap()).unwrap();
            let peer = case.get("peer").map(|it| PeerKey::parse(text(it)).unwrap());
            let home = request.audience.clone();
            let came = Came::to(&home, peer, case["reads"].as_u64().unwrap()).unwrap();
            let sign_in = SignInRequest::of(request, &home, came).unwrap();
            let what = Unattended::SignIn(&sign_in);
            let signature = holder.sign_unattended(what).unwrap();
            let answer = sign_in.answer(&holder.key(), &signature);
            assert_eq!(answer.to_json(), value(&case["answer"]).unwrap(), "{name}");
        }
    }

    #[test]
    fn a_confirmation_is_of_the_home_that_asks() {
        let signing = confirm_signing(&home(), "Store this credential", 1);
        assert!(ConfirmRecord::read(&signing, &home()).is_some());
        let elsewhere = Home::parse("https://bob.example").unwrap();
        assert!(ConfirmRecord::read(&signing, &elsewhere).is_none());
        assert!(ConfirmRecord::read("eyJhIjoxfQ", &home()).is_none());
        // One to sign in is no change, and nor is one that shows no record.
        let requests = vectors("sign_in");
        for name in ["sign_in", "confirm"] {
            let request = requests.section("requests")[name]["request"].to_string();
            let request = fragment(&prima::json::read(request.as_bytes()).unwrap());
            assert!(ConfirmRecord::read(&request, &home()).is_none(), "{name}");
        }
    }

    /// A platform that signs whatever it is handed: what holds a presence
    /// to its record and its time is the host's own, and not its.
    #[test]
    fn a_presence_signs_the_one_record_it_was_given_for() {
        let clock = Arc::new(FakeClock::at(1_000));
        let watch = Arc::new(FakeLockWatch::unlocked());
        let holder = Arc::new(FakeHolder::new([3; 32], watch.clone()));
        let keys = signed_in(&holder, &watch);
        let presence = FakePresence::new(clock.clone());
        let record =
            |nth| ConfirmRecord::read(&confirm_signing(&home(), "Store", nth), &home()).unwrap();
        let (one, other) = (record(1), record(2));
        let attend = |standing: &Standing| {
            let face = face(&one, standing);
            wait_for(presence.confirm(&face)).unwrap()
        };
        let standing = Standing::new();
        let (first, second) = (attend(&standing), attend(&standing));
        let signed = keys.confirm(first, &one, clock.now().steady).unwrap();
        // It verifies as the home verifies it.
        let answer = DeviceAnswer::read(&parse_fragment(&signed).unwrap()).unwrap();
        assert_eq!(answer.kid, holder.key().kid());
        let key = ed25519_dalek::VerifyingKey::from_bytes(&holder.key().0).unwrap();
        let signature = ed25519_dalek::Signature::from_bytes(&answer.signature);
        assert!(key.verify_strict(&one.message(), &signature).is_ok());
        // Two presences came of one prompt, and it is one decision.
        let now = clock.now().steady;
        assert_eq!(keys.confirm(second, &one, now), Err(HolderError::Cancelled));

        let standing = Standing::new();
        let refused = keys.confirm(attend(&standing), &other, now);
        assert_eq!(refused, Err(HolderError::OtherRecord));
        for (passed, came) in [(0, true), (ATTENDED_MS - 1, true), (ATTENDED_MS, false)] {
            let standing = Standing::new();
            let attended = attend(&standing);
            let signed = keys.confirm(attended, &one, now + passed);
            assert_eq!(signed.is_ok(), came, "{passed}");
        }
        let standing = Standing::new();
        let over = attend(&standing);
        drop(standing);
        assert_eq!(keys.confirm(over, &one, now), Err(HolderError::Cancelled));
        let standing = Standing::new();
        watch.enter(DeviceState::Locked);
        assert_eq!(
            keys.confirm(attend(&standing), &one, now),
            Err(HolderError::Locked)
        );
    }
}
