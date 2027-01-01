// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The accounts of a proof's people, as the proof made them
//! (tests/lib/accounts.mjs): who each is at the account directory, and the
//! device's key by which they come to a home. The other keys of theirs that the
//! file has are not read.

use std::collections::BTreeMap;
use std::path::Path;

use ed25519_dalek::{Signer as _, SigningKey};
use prima::b64;
use prima::device::came::{Came, READS};
use prima::device::hello;
use prima::digest::Digest;
use prima::identity::sign_in::{DeviceAnswer, Request};
use serde::Deserialize;

use crate::{Failed, failed};

/// A device's key, by the seed it is made from.
#[derive(Deserialize)]
struct Seed {
    seed: String,
}

/// One account, with its log as its directory serves it.
#[derive(Deserialize)]
pub(crate) struct Account {
    pub(crate) identifier: String,
    device: Seed,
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

    pub(crate) fn device(&self) -> Result<Digest, Failed> {
        Ok(Digest::of(self.key()?.verifying_key().as_bytes()))
    }

    /// What its device answers a home with that asks it who it is of, at an
    /// address that it came to through no link.
    pub(crate) fn device_answers(&self, request: &Request) -> Result<DeviceAnswer, Failed> {
        let came = Came::to(&request.audience, None, READS);
        let came = came.ok_or_else(|| Failed("a home is described by its link".to_owned()))?;
        let signed = hello::signing_bytes(request, &came);
        Ok(DeviceAnswer {
            challenge: request.challenge,
            kid: self.device()?,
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
