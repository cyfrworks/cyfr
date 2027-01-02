// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! An account service for the tests of an account that is made in the app.

use std::collections::BTreeMap;

use prima::identity::directory::{Name, Unwritten};
use prima::identity::registry::{
    LIFETIME_MS, Operation, Refused, Request as Asked, Signed, Terms, Undone,
};
use prima::identity::web_authn::Assertion;
use prima::identity::{Entry, Identifier, Key, State, Verifier as _};
use prima::json::Value;

use super::directory;
use crate::curves::Curves;
use crate::making::{Answered, Question};
use crate::outside::Wall;
use crate::signin::{Called, Directory};

/// An account service with room for one new account, which does what it is asked.
pub struct FakeAccounts {
    /// The version of the terms that it has.
    pub terms: String,
    pub log: Vec<Value>,
    pub accepted: Vec<String>,
    /// Whose each name is.
    pub names: BTreeMap<String, Identifier>,
    /// All that the registry was sent, as it was sent.
    went: Vec<String>,
}

impl Default for FakeAccounts {
    fn default() -> Self {
        Self {
            terms: "v1".to_owned(),
            log: Vec::new(),
            accepted: Vec::new(),
            names: BTreeMap::new(),
            went: Vec::new(),
        }
    }
}

fn bytes_of(text: &serde_json::Value) -> Vec<u8> {
    let text = text.as_str().expect("text");
    prima::b64::decode_url(text).expect("it is encoded")
}

impl FakeAccounts {
    /// What came of `question`, where nothing is in the way.
    pub fn answers(&mut self, question: Question, now: Wall) -> Answered {
        match question {
            Question::Terms => Answered::Terms(Ok(self.offers())),
            Question::Holder(name) => Answered::Holder(Ok(self.holder(&name))),
            Question::Registers { entry, .. } | Question::Appends { entry, .. } => {
                Answered::Wrote(self.writes(&entry))
            }
            Question::Does(signed) => {
                let request = self.is_sent(*signed);
                Answered::Did(self.does(&request, now))
            }
        }
    }

    pub fn offers(&self) -> Terms {
        Terms {
            version: self.terms.clone(),
            title: "Terms".to_owned(),
            text: "# One".to_owned(),
        }
    }

    pub fn holder(&self, name: &Name) -> Option<Identifier> {
        self.names.get(&name.to_string()).copied()
    }

    /// The account's log, and the name that it has.
    pub fn reads(&self, account: &Identifier) -> Directory {
        let held = self.names.iter().find(|it| it.1 == account);
        Directory::Answered {
            log: self.log.clone(),
            handle: held.map_or(Called::Nothing, |it| Called::Held(it.0.clone())),
        }
    }

    /// The directory takes the next entry, and one that it has.
    pub fn writes(&mut self, entry: &Entry) -> Result<(), Undone<Unwritten>> {
        let value = entry.to_json();
        if self.log.contains(&value) {
            return Ok(());
        }
        assert_eq!(entry.seq, self.log.len() as u64);
        self.log.push(value);
        Ok(())
    }

    /// The registry holds what it is sent to the account's log, and takes nothing twice.
    pub fn is_sent(&mut self, signed: Signed) -> Asked {
        let (request, went) = signed.into_parts();
        assert!(!self.went.contains(&went), "it is sent twice");
        self.is_signed(&request, &went);
        self.went.push(went);
        request
    }

    fn is_signed(&self, request: &Asked, went: &str) {
        let state = State::walk(&self.log, &Curves).expect("a log");
        let sig = serde_json::from_str::<serde_json::Value>(went).expect("JSON")["sig"].clone();
        let signed = request.signing_bytes();
        if let Some(sig) = sig.as_str() {
            let sig = bytes_of(&sig.into()).try_into().expect("a signature");
            let by = |key| Curves.ed25519(key, signed.as_bytes(), &sig);
            assert!(state.recovery.iter().any(by));
            return;
        }
        let sig = Assertion {
            authenticator_data: bytes_of(&sig["authenticator_data"]),
            client_data: bytes_of(&sig["client_data"]),
            signature: bytes_of(&sig["signature"]),
        };
        let (challenge, home) = (request.challenge(), directory().home());
        let by = |key: &Key| sig.verify(&key.point, &challenge, &home, &Curves).is_ok();
        assert!(state.keys.iter().any(by));
    }

    /// As the registry does it.
    pub fn does(&mut self, request: &Asked, now: Wall) -> Result<(), Undone<Refused>> {
        assert!(request.expires_at() > now);
        assert!(request.expires_at() <= now + LIFETIME_MS);
        let account = Identifier::of(&Entry::read(&self.log[0]).expect("an entry"));
        match request.operation() {
            Operation::Accept { version } => {
                if *version != self.terms {
                    return Err(Undone::Refused(Refused::PolicyRequired));
                }
                self.accepted.push(version.clone());
            }
            Operation::Claim { name } => {
                let name = name.to_string();
                if self.names.values().any(|it| *it == account) {
                    return Err(Undone::Refused(Refused::HasOther));
                }
                if self.names.contains_key(&name) {
                    return Err(Undone::Refused(Refused::Taken));
                }
                if !self.accepted.contains(&self.terms) {
                    return Err(Undone::Refused(Refused::PolicyRequired));
                }
                self.names.insert(name, account);
            }
        }
        Ok(())
    }
}
