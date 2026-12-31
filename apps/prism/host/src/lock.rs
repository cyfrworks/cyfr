// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The host owns the lock. No platform's key store is trusted to refuse
//! while the screen is locked, so the host watches the device itself and
//! holds the key to what it sees.
//!
//! It fails closed. A signature is made only while the device is unlocked,
//! read at that call, and `Unknown` is locked. A watch that could not be
//! registered leaves the key locked for good, and says why.

use std::collections::BTreeMap;
use std::sync::Arc;

use prima::identity::grammar::Home;

use crate::keys::{Attended, ConfirmRecord, Holder, HolderError, PublicKey, Signature, Unattended};
use crate::outside::Steady;
use crate::signin::SignIn;

/// What the system says of the device.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DeviceState {
    Unlocked,
    Locked,
    /// The device is open, and what keeps its key is not.
    KeyLocked,
    Suspended,
    Unknown,
}

/// The system takes no watch: what it said.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WatchError(pub String);

impl std::fmt::Display for WatchError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "this device's lock cannot be watched: {}", self.0)
    }
}

impl std::error::Error for WatchError {}

/// The device's lock, as `prism-platform` watches it.
pub trait LockWatch: Send + Sync {
    fn state(&self) -> DeviceState;
    fn watch(&self, on: Box<dyn Fn(DeviceState) + Send + Sync>) -> Result<(), WatchError>;
}

/// The device's key behind the device's lock: the one way anything here has
/// something signed.
pub struct Keys {
    holder: Arc<dyn Holder>,
    watch: Arc<dyn LockWatch>,
    watched: Result<(), WatchError>,
    /// The key of the account that is signed in, and none while nobody is.
    key: Option<PublicKey>,
    /// When each home is next due a proof with nobody there.
    renewals: BTreeMap<String, Steady>,
}

impl Keys {
    /// `on` is told of each change, for `changed` to be called with it.
    pub fn new(
        holder: Arc<dyn Holder>,
        watch: Arc<dyn LockWatch>,
        on: Box<dyn Fn(DeviceState) + Send + Sync>,
    ) -> Self {
        let watched = watch.watch(on);
        Self {
            holder,
            watch,
            watched,
            key: None,
            renewals: BTreeMap::new(),
        }
    }

    /// Why nothing is ever signed here, where the lock cannot be watched.
    pub fn fault(&self) -> Option<&WatchError> {
        self.watched.as_ref().err()
    }

    /// The key it signs with, while somebody is signed in.
    pub fn key(&self) -> Option<PublicKey> {
        self.key
    }

    /// Holds the key to how `sign_in` stands. A device that has a key, and
    /// an account that lists it, sign nothing until that account's person
    /// has confirmed it; and nothing else says that they have.
    pub fn follow(&mut self, sign_in: &SignIn) {
        self.key = sign_in.known().filter(|_| sign_in.is_signed_in());
        if self.key.is_none() {
            self.renewals.clear();
        }
    }

    /// Has the person asked to open what keeps the key, where that alone is
    /// locked.
    pub fn asks_to_open(&self) {
        self.holder.asks_to_open();
    }

    /// How the device stands at this moment. Of one that cannot be watched
    /// nothing is known.
    pub fn state(&self) -> DeviceState {
        match self.watched {
            Ok(()) => self.watch.state(),
            Err(_) => DeviceState::Unknown,
        }
    }

    pub fn is_unlocked(&self) -> bool {
        self.state() == DeviceState::Unlocked
    }

    fn unlocked(&self) -> Result<PublicKey, HolderError> {
        if !self.is_unlocked() {
            return Err(HolderError::Locked);
        }
        self.key.ok_or(HolderError::SignedOut)
    }

    pub fn sign_unattended(&self, what: Unattended<'_>) -> Result<Signature, HolderError> {
        self.unlocked()?;
        self.holder.sign_unattended(what)
    }

    /// `record` signed for the person who was there for it, as
    /// `system.settle` carries it.
    pub(crate) fn confirm(
        &self,
        attended: Attended,
        record: &ConfirmRecord,
        now: Steady,
    ) -> Result<String, HolderError> {
        let key = self.unlocked()?;
        attended.spend(record, now)?;
        let signature = self.holder.sign_confirmation(attended, record)?;
        Ok(record.signed(&key, &signature))
    }

    /// Has a proof made for `home` at `at`. A device that is locked
    /// schedules none.
    pub fn renew_at(&mut self, home: &Home, at: Steady) {
        if self.unlocked().is_ok() {
            self.renewals.insert(home.as_str().to_owned(), at);
        }
    }

    /// When the next proof is due.
    pub(crate) fn next(&self) -> Option<Steady> {
        self.renewals.values().min().copied()
    }

    /// The homes a proof is due for by `now`, each once.
    pub fn due(&mut self, now: Steady) -> Vec<Home> {
        if !self.is_unlocked() {
            self.renewals.clear();
        }
        let due: Vec<String> = self
            .renewals
            .iter()
            .filter(|(_, at)| now >= **at)
            .map(|(home, _)| home.clone())
            .collect();
        for home in &due {
            self.renewals.remove(home);
        }
        due.iter().filter_map(|home| Home::parse(home)).collect()
    }

    /// The device's state changed. On anything but an unlock every proof that
    /// was to be made is forgotten. It answers whether the device is
    /// unlocked: where it is not, whoever calls cancels each pending decision
    /// and its prompt too.
    pub fn changed(&mut self, state: DeviceState) -> bool {
        if state == DeviceState::Unlocked && self.is_unlocked() {
            return true;
        }
        self.renewals.clear();
        false
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::proof::ProofRequest;
    use crate::testkit::{FakeHolder, FakeLockWatch, following, signed_in};
    use prima::testkit::vectors;

    fn home() -> Home {
        Home::parse("https://alice.example").unwrap()
    }

    /// The proof to connect the vectors have their first device asked for.
    fn asked(holder: &FakeHolder) -> ProofRequest {
        let vectors = vectors("device_cert");
        let mut challenge = vectors.section("challenges")["connect"].clone();
        challenge["device_key"] = prima::b64::encode_url(&holder.key().0).into();
        let challenge = prima::json::read(challenge.to_string().as_bytes()).unwrap();
        ProofRequest::read(&challenge, &home(), &holder.key(), 0).unwrap()
    }

    fn keys(watch: &Arc<FakeLockWatch>) -> (Keys, Arc<FakeHolder>) {
        let holder = Arc::new(FakeHolder::new([3; 32], watch.clone()));
        (signed_in(&holder, watch), holder)
    }

    #[test]
    fn nothing_is_signed_unless_the_device_is_unlocked() {
        let watch = Arc::new(FakeLockWatch::unlocked());
        let (keys, holder) = keys(&watch);
        let proof = asked(&holder);
        assert!(keys.sign_unattended(Unattended::Proof(&proof)).is_ok());
        for state in [
            DeviceState::Locked,
            DeviceState::KeyLocked,
            DeviceState::Suspended,
            DeviceState::Unknown,
        ] {
            // It is read at the call: nobody has been told of the change.
            watch.set(state);
            let signed = keys.sign_unattended(Unattended::Proof(&proof));
            assert_eq!(signed, Err(HolderError::Locked), "{state:?}");
        }
        watch.set(DeviceState::Unlocked);
        assert!(keys.sign_unattended(Unattended::Proof(&proof)).is_ok());
    }

    #[test]
    fn a_lock_that_cannot_be_watched_is_locked() {
        let watch = Arc::new(FakeLockWatch::refusing("no login manager"));
        let (keys, holder) = keys(&watch);
        assert_eq!(watch.state(), DeviceState::Unlocked);
        assert!(!keys.is_unlocked());
        let signed = keys.sign_unattended(Unattended::Proof(&asked(&holder)));
        assert_eq!(signed, Err(HolderError::Locked));
        assert!(
            keys.fault()
                .unwrap()
                .to_string()
                .contains("no login manager")
        );
    }

    #[test]
    fn a_lock_forgets_what_was_to_be_signed() {
        let watch = Arc::new(FakeLockWatch::unlocked());
        let (mut keys, _) = keys(&watch);
        keys.renew_at(&home(), 100);
        assert!(keys.due(99).is_empty());
        assert_eq!(keys.due(100), [home()]);
        assert!(keys.due(200).is_empty(), "each is due once");
        for state in [DeviceState::Locked, DeviceState::Suspended] {
            keys.renew_at(&home(), 100);
            watch.set(state);
            assert!(!keys.changed(state));
            keys.renew_at(&home(), 100);
            watch.set(DeviceState::Unlocked);
            assert!(keys.changed(DeviceState::Unlocked));
            assert!(keys.due(1_000).is_empty(), "{state:?}");
        }
        // An unlock that is told of late, once the device is locked again.
        watch.set(DeviceState::Locked);
        assert!(!keys.changed(DeviceState::Unlocked));
    }

    /// Rule 7: a key an account lists signs nobody in, and signs nothing.
    #[test]
    fn a_listed_key_signs_nothing_until_its_person_is_signed_in() {
        let watch = Arc::new(FakeLockWatch::unlocked());
        let (mut keys, holder) = keys(&watch);
        let proof = asked(&holder);
        keys.renew_at(&home(), 100);
        keys.follow(&following(&holder, false));
        assert_eq!(keys.key(), None);
        let signed = keys.sign_unattended(Unattended::Proof(&proof));
        assert_eq!(signed, Err(HolderError::SignedOut));
        assert!(
            keys.due(1_000).is_empty(),
            "what was to be proved is forgotten"
        );
        keys.renew_at(&home(), 100);
        keys.follow(&following(&holder, true));
        assert!(keys.due(1_000).is_empty());
        assert!(keys.sign_unattended(Unattended::Proof(&proof)).is_ok());
    }
}
