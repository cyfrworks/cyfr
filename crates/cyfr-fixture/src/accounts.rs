// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The accounts of a proof's people, as the proof made them
//! (tests/lib/accounts.mjs): who each is at the account directory, the key of the
//! device by which they come to a home, and the passkey that lets it in. The recovery
//! key of theirs that the file has is not read.

use std::collections::BTreeMap;
use std::path::Path;

use ed25519_dalek::{Signer as _, SigningKey};
use prima::b64;
use prima::device::came::{Came, READS};
use prima::device::hello;
use prima::digest::Digest;
use prima::identity::Identifier;
use prima::identity::grammar::Address;
use prima::identity::sign_in::{DeviceAnswer, PasskeyAnswer, Request};
use prima::identity::web_authn::Assertion;
use serde::Deserialize;

use crate::{Failed, failed};

/// A device's key, by the seed it is made from.
#[derive(Deserialize)]
struct Seed {
    seed: String,
}

/// A passkey, as an authenticator holds it.
#[derive(Deserialize)]
struct Passkey {
    credential_id: String,
    private: String,
}

/// One account, with its log as its directory serves it.
#[derive(Deserialize)]
pub(crate) struct Account {
    pub(crate) identifier: String,
    device: Seed,
    passkey: Passkey,
    log: Vec<String>,
}

/// All a file holds: the accounts at one directory, by what the proof calls
/// them.
#[derive(Deserialize)]
pub(crate) struct Accounts {
    pub(crate) directory: String,
    accounts: BTreeMap<String, Account>,
}

impl Account {
    fn key(&self) -> Result<SigningKey, Failed> {
        let seed = b64::decode_url(&self.device.seed).and_then(|seed| seed.try_into().ok());
        let unread = || {
            Failed(format!(
                "the device's key of {} does not read",
                self.identifier
            ))
        };
        Ok(SigningKey::from_bytes(&seed.ok_or_else(unread)?))
    }

    /// The public half of its device's key.
    pub(crate) fn device(&self) -> Result<[u8; 32], Failed> {
        Ok(self.key()?.verifying_key().to_bytes())
    }

    /// What its passkey answers `request` with, on the pages of `directory`.
    pub(crate) fn passkey_answers(
        &self,
        request: &Request,
        directory: &str,
    ) -> Result<PasskeyAnswer, Failed> {
        let unread = || Failed(format!("the passkey of {} does not read", self.identifier));
        let private = b64::decode_url(&self.passkey.private).ok_or_else(unread)?;
        let key = p256::ecdsa::SigningKey::from_slice(&private).map_err(|_| unread())?;
        let pages = Address::parse(directory);
        let pages = pages.ok_or_else(|| Failed(format!("{directory} is no directory")))?;
        let origin = pages.home();
        let challenge = b64::encode_url(request.digest().as_bytes());
        let client_data = format!(
            r#"{{"type":"webauthn.get","challenge":"{challenge}","origin":"{}","crossOrigin":false}}"#,
            origin.as_str()
        );
        // The site's digest, the user present and verified, and a counter.
        let site = Digest::of(origin.host().as_bytes());
        let authenticator_data = [site.as_bytes().as_slice(), &[0x05, 0, 0, 0, 0]].concat();
        let client = Digest::of(client_data.as_bytes());
        let signed = [authenticator_data.as_slice(), client.as_bytes()].concat();
        let signature: p256::ecdsa::Signature = key.sign(&signed);
        Ok(PasskeyAnswer {
            challenge: request.challenge,
            identifier: Identifier::parse(&self.identifier).ok_or_else(unread)?,
            credential_id: b64::decode_url(&self.passkey.credential_id).ok_or_else(unread)?,
            assertion: Assertion {
                authenticator_data,
                client_data: client_data.into_bytes(),
                signature: signature.to_der().as_bytes().to_vec(),
            },
        })
    }

    /// What its device answers a home with that asks it to prove its key, at an
    /// address that it came to through no link.
    pub(crate) fn device_answers(&self, request: &Request) -> Result<DeviceAnswer, Failed> {
        let came = Came::to(&request.audience, None, READS);
        let came = came.ok_or_else(|| Failed("a home is described by its link".to_owned()))?;
        let signed = hello::signing_bytes(request, &came);
        Ok(DeviceAnswer {
            challenge: request.challenge,
            kid: Digest::of(&self.device()?),
            signature: self.key()?.sign(signed.as_bytes()).to_bytes(),
        })
    }
}

impl Accounts {
    pub(crate) fn read(file: &Path) -> Result<Self, Failed> {
        let text = std::fs::read_to_string(file).map_err(failed(file.display()))?;
        serde_json::from_str(&text).map_err(failed(file.display()))
    }

    pub(crate) fn named(&self, name: &str) -> Result<&Account, Failed> {
        let account = self.accounts.get(name);
        account.ok_or_else(|| Failed(format!("there is no account {name}")))
    }

    /// The log of the account `identifier`, if it is one of these.
    pub(crate) fn log_of(&self, identifier: &str) -> Option<&[String]> {
        let mut all = self.accounts.values();
        let account = all.find(|account| account.identifier == identifier)?;
        Some(&account.log)
    }
}
