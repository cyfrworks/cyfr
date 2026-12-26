// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The device of a test's account: what it says and signs, and how the
//! account's log comes to list it or to list it no more.

use prima::digest::Digest;
use prima::identity::grammar::Home;
use prima::identity::sign_in::{DeviceAnswer, Request};
use prima::identity::{Change, Entry, Identifier, Key, Signature, Signer};
use prima::json;
use prima::{Ingress, PersonId};

use super::account::{Account, hash_of, seed};
use super::{HOME, SESSION_MS};
use crate::device::proof::{Binding, Challenge, Proof};
use crate::device::wire::{Admission, Hello, Holder};
use crate::device::{Id, Signer as _};
use crate::devices::Connection;
use crate::gate::PersonCaller;

/// `person`, by the device of `account`, connected on this machine to a
/// test's home for as long as a test's session lasts.
pub fn connected(person: PersonId, account: &Account) -> PersonCaller {
    let key = account.device.verifying_key().to_bytes();
    let home = Home::parse(HOME).expect("a test's home is one");
    let until = arca::WallTime(arca::testkit::EPOCH.0 + SESSION_MS);
    PersonCaller {
        person,
        ingress: Ingress::Loopback,
        session: None,
        device: Some(Connection::of(key, home, until)),
        frame: None,
    }
}

impl Account {
    /// The id of its device's key, as a log names it.
    pub fn device_kid(&self) -> Digest {
        Digest::of(self.device.verifying_key().as_bytes())
    }

    /// Its device's first word to a home.
    pub fn device_hello(&self, name: &str, admission: Option<Admission>) -> Hello {
        Hello {
            kid: self.device_kid(),
            identifier: Identifier::parse(&self.identifier).unwrap(),
            holder: Holder::Software,
            display_name: name.to_owned(),
            admission,
        }
    }

    /// What its device answers a sign-in with.
    pub fn device_answers(&self, request: &Request) -> DeviceAnswer {
        DeviceAnswer {
            challenge: request.challenge,
            kid: self.device_kid(),
            signature: self.device.sign(request.digest().as_bytes()),
        }
    }

    /// Its device's proof of `challenge`.
    pub fn device_proves(&self, challenge: &Challenge) -> Proof {
        challenge.clone().prove(&self.device)
    }

    /// The lock of `session` its device signs under `binding`.
    pub fn device_locks(&self, binding: &Binding, session: &str) -> Proof {
        let session = Id::parse(session).unwrap();
        Challenge::lock(binding.clone(), session).prove(&self.device)
    }

    /// Its log with one more entry, signed by the recovery key `key`.
    fn grown(&self, change: Change, key: &str) -> Vec<String> {
        let key = ed25519_dalek::SigningKey::from_bytes(&seed(key));
        let mut entry = Entry {
            prev: Some(hash_of(self.log.last().unwrap())),
            seq: self.log.len() as u64,
            at: 1_790_000_003_000,
            signer: Signer::Recovery(Digest::of(key.verifying_key().as_bytes())),
            change,
            signature: None,
        };
        let signed = key.sign(entry.signing_bytes().as_bytes());
        entry.signature = Some(Signature::Ed25519(signed));
        let mut log = self.log.clone();
        log.push(json::write(&entry.to_json()));
        log
    }

    /// The account's log with one more entry, in which `key`, its recovery
    /// key as the vectors name it, removes its device.
    pub fn without_its_device(&self, key: &str) -> Vec<String> {
        let kid = self.device_kid();
        self.grown(Change::RemoveKey { kid }, key)
    }

    /// The account once `key`, its recovery key as the vectors name it, has
    /// added its device.
    pub fn with_its_device(mut self, key: &str) -> Self {
        let public = self.device.verifying_key().to_bytes();
        let change = Change::AddKey {
            key: Key::Device { public },
            aaguid: None,
        };
        self.log = self.grown(change, key);
        self
    }
}
