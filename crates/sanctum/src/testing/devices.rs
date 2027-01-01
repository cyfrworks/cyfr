// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The device of a test's account: what it says and signs, and how the
//! account's log comes to list it or to list it no more.

use arca::Lane;
use prima::device::came::{Came, READS};
use prima::device::hello;
use prima::device::proof::{Binding, Challenge, Proof};
use prima::device::whose::{self, HomeKey, MOST_MS, NONCE_BYTES, NotIts, Question, Statement};
use prima::device::wire::{Admission, Hello, Holder};
use prima::device::{Id, Signer as _};
use prima::digest::Digest;
use prima::identity::grammar::Home;
use prima::identity::sign_in::{DeviceAnswer, Request};
use prima::identity::{Change, Entry, Identifier, Key, Signature, Signer};
use prima::json;
use prima::link::{PeerKey, private_address};
use prima::teller::{Answer, Job};
use prima::{Ingress, PersonId, Refusal, b64};

use super::account::{Account, hash_of, seed};
use super::{HOME, SESSION_MS};
use crate::Sanctum;
use crate::devices::Connection;
use crate::gate::{Caller, PersonCaller};
use crate::people::{Curves, Signs, held_of};
use crate::rows::{DeviceRow, DeviceState};

/// Puts the device of `account` in the rows as one of `person`'s that
/// `stands` as the word of its state says, among the keys the home has read
/// of their account, and answers them by it: for someone nobody signs in as.
pub async fn has_device(
    sanctum: &Sanctum,
    person: PersonId,
    account: &Account,
    stands: &str,
) -> Caller {
    let core = sanctum.core.clone();
    let caller = connected(person, account);
    let (connection, kid) = (caller.device.clone(), account.device_kid());
    let public = account.device.verifying_key().to_bytes();
    let state = match stands {
        "waiting" => DeviceState::Waiting,
        "admitted" => DeviceState::Admitted,
        "removed" => DeviceState::Removed,
        _ => panic!("{stands} is no state of a device"),
    };
    let written = sanctum.core.store.write(Lane::Normal, move |tx| {
        let (rows, now) = (core.rows_mut(tx), tx.now().0);
        let mut row = rows.person(person)?.expect("the home knows them");
        let mut read = held_of(&row)?;
        read.keys.push(Key::Device { public });
        row.log = json::write(&read.to_json());
        rows.set_person(&row)?;
        rows.add_device(&DeviceRow {
            kid,
            person,
            name: "device".to_owned(),
            calls_itself: None,
            certificate: None,
            signer: None,
            state,
            put_out: false,
            suspended: false,
            unread: false,
            at: now,
            here_at: now,
            ended_by: None,
        })?;
        if let Some(connection) = connection.filter(|_| state == DeviceState::Admitted) {
            core.connections.begin(tx, connection);
        }
        Ok::<_, Refusal>(())
    });
    written.await.expect("the device's row is written");
    caller.into()
}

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
    }
}

/// The key that every test's home is known by, which its teller alone has.
fn lasting() -> ed25519_dalek::SigningKey {
    let seed = Digest::of(b"the key that a test's home is known by");
    ed25519_dalek::SigningKey::from_bytes(seed.as_bytes())
}

/// The public half of it.
pub fn home_key() -> HomeKey {
    HomeKey::of(lasting().verifying_key().to_bytes())
}

/// A question's nonce, drawn as a device draws it.
pub fn nonce() -> [u8; NONCE_BYTES] {
    crate::entropy::bytes().unwrap()
}

/// Whether `answer` is a test's home's to `question` at `now`, as a device that
/// knows the home holds it.
pub fn is_shown(answer: &whose::Answer, question: &Question, now: u64) -> Result<(), NotIts> {
    answer.is_of(&home_key(), question, now, &Curves)
}

/// The address a test's home has by its link.
pub fn linked() -> String {
    private_address(&home_key(), std::num::NonZeroU16::new(4000).unwrap())
}

/// The teller's word at `now` for the key that `job` names, where it asks for
/// one.
pub fn vouched(job: &Job, now: u64) -> Option<Answer> {
    let Job::Vouch { key, .. } = job else {
        return None;
    };
    let key = b64::decode_url(key)?.try_into().ok()?;
    let until = now + MOST_MS;
    let statement = Statement::make(key, until, &Signs(&lasting()));
    Some(Answer::Vouched {
        home_key: home_key().to_string(),
        until,
        sig: b64::encode_url(statement.sig()),
    })
}

impl Account {
    /// The same account at another device of its person's, one of a key of
    /// its own for each `number`, which no log lists yet.
    pub fn at_device(mut self, number: u64) -> Self {
        let of = &self.identifier;
        let seed = Digest::of(format!("the key of device {number} of {of}").as_bytes());
        self.device = ed25519_dalek::SigningKey::from_bytes(seed.as_bytes());
        self
    }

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
            reads: READS,
        }
    }

    /// What its device answers that is asked to sign in as it says hello, and
    /// came by the installation `peer` or by none.
    pub fn device_answers(&self, request: &Request, peer: Option<PeerKey>) -> DeviceAnswer {
        let came = Came::to(&request.audience, peer, READS).expect("it came so");
        let signed = hello::signing_bytes(request, &came);
        DeviceAnswer {
            challenge: request.challenge,
            kid: self.device_kid(),
            signature: Signs(&self.device).sign(signed.as_bytes()),
        }
    }

    /// Its device's proof of `challenge`.
    pub fn device_proves(&self, challenge: &Challenge) -> Proof {
        challenge.clone().prove(&Signs(&self.device))
    }

    /// The lock of `session` its device signs under `binding`.
    pub fn device_locks(&self, binding: &Binding, session: &str) -> Proof {
        let session = Id::parse(session).unwrap();
        Challenge::lock(binding.clone(), session).prove(&Signs(&self.device))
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
        let signed = Signs(&key).sign(entry.signing_bytes().as_bytes());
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
