// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The accounts of a proof's people: who each is at the account directory,
//! and the keys they sign with, which their platform keeps for real people and
//! a file of the proof's keeps here.
//!
//! An account begins with a recovery key, which adds a passkey, what its
//! person signs in at a browser with, and a device's key.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use ed25519_dalek::Signer as _;
use prima::b64;
use prima::digest::Digest;
use prima::identity::grammar::Address;
use prima::identity::sign_in::{DeviceAnswer, Request};
use prima::identity::{Change, Entry, Identifier, Key, Signature, Signer};
use prima::json;
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::stand_in::StandIn;
use crate::{Failed, cell, failed, random};

/// When every entry says it was made. Its directory believes no entry's word
/// for the time, and nothing is decided by it.
const MADE_AT: u64 = 1_790_000_000_000;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Asked {
    file: PathBuf,
    directory: String,
    stand_in: Option<String>,
    names: Vec<String>,
}

/// A device's key or a recovery key.
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Seed {
    kid: String,
    seed: String,
    public: String,
}

/// A passkey, as a browser's authenticator is given one: every member in
/// base64url, the private one the key's 32 bytes and the public one its
/// uncompressed point.
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Passkey {
    kid: String,
    credential_id: String,
    private: String,
    public: String,
}

/// One account, with its log as its directory serves it.
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Account {
    pub(crate) identifier: String,
    recovery: Seed,
    passkey: Passkey,
    device: Seed,
    pub(crate) log: Vec<String>,
}

/// All a file holds: the accounts at one directory, by what the proof calls
/// them.
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Accounts {
    pub(crate) directory: String,
    accounts: BTreeMap<String, Account>,
}

impl Seed {
    fn draw() -> Result<(Self, ed25519_dalek::SigningKey), Failed> {
        let seed = random()?;
        let key = ed25519_dalek::SigningKey::from_bytes(&seed);
        let public = key.verifying_key().to_bytes();
        let held = Self {
            kid: Digest::of(&public).to_string(),
            seed: b64::encode_url(&seed),
            public: b64::encode_url(&public),
        };
        Ok((held, key))
    }

    fn key(&self) -> Result<ed25519_dalek::SigningKey, Failed> {
        let seed = b64::decode_url(&self.seed).and_then(|seed| seed.try_into().ok());
        let seed = seed.ok_or_else(|| Failed(format!("the key {} does not read", self.kid)))?;
        Ok(ed25519_dalek::SigningKey::from_bytes(&seed))
    }
}

impl Passkey {
    fn draw() -> Result<(Self, Key), Failed> {
        let (private, credential_id) = (random::<32>()?, random::<32>()?);
        let key = p256::ecdsa::SigningKey::from_slice(&private).map_err(failed("a passkey"))?;
        let point = key.verifying_key().to_sec1_point(false);
        let point: [u8; 65] = point.as_bytes().try_into().map_err(failed("a passkey"))?;
        let public = Key::Passkey {
            point,
            credential_id: credential_id.to_vec(),
        };
        let held = Self {
            kid: public.kid().to_string(),
            credential_id: b64::encode_url(&credential_id),
            private: b64::encode_url(&private),
            public: b64::encode_url(&point),
        };
        Ok((held, public))
    }
}

impl Account {
    fn draw(directory: &Address) -> Result<Self, Failed> {
        let (recovery, signs) = Seed::draw()?;
        let (passkey, at_a_browser) = Passkey::draw()?;
        let (device, on_a_machine) = Seed::draw()?;
        let changes = [
            Change::Genesis {
                directory: directory.clone(),
                recovery: vec![signs.verifying_key().to_bytes()],
            },
            Change::AddKey {
                key: at_a_browser,
                aaguid: None,
            },
            Change::AddKey {
                key: Key::Device {
                    public: on_a_machine.verifying_key().to_bytes(),
                },
                aaguid: None,
            },
        ];
        let signer = Signer::Recovery(Digest::of(signs.verifying_key().as_bytes()));
        let mut log = Vec::new();
        let (mut prev, mut identifier) = (None, String::new());
        for (seq, change) in (0..).zip(changes) {
            let mut entry = Entry {
                prev,
                seq,
                at: MADE_AT,
                signer,
                change,
                signature: None,
            };
            let signed = signs.sign(entry.signing_bytes().as_bytes());
            entry.signature = Some(Signature::Ed25519(signed.to_bytes()));
            let hash = entry.hash();
            if seq == 0 {
                identifier = format!("{}_{}", Identifier::PREFIX, hash.hex());
            }
            prev = Some(hash);
            log.push(json::write(&entry.to_json()));
        }
        Ok(Self {
            identifier,
            recovery,
            passkey,
            device,
            log,
        })
    }

    pub(crate) fn device(&self) -> Result<Digest, Failed> {
        let key = self.device.key()?.verifying_key();
        Ok(Digest::of(key.as_bytes()))
    }

    /// What its device answers a home with that asks it who it is of.
    pub(crate) fn device_answers(&self, request: &Request) -> Result<DeviceAnswer, Failed> {
        let key = self.device.key()?;
        Ok(DeviceAnswer {
            challenge: request.challenge,
            kid: self.device()?,
            signature: key.sign(request.digest().as_bytes()).to_bytes(),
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

    /// Puts these in the place of what `file` has, whole or not at all.
    fn keep(&self, file: &Path) -> Result<(), Failed> {
        let text = serde_json::to_string(self).map_err(failed("the accounts"))?;
        let part = file.with_extension(format!("part-{}", std::process::id()));
        cell::write(&part, &text, 0o600)?;
        std::fs::rename(&part, file).map_err(failed(file.display()))
    }
}

/// What the proof calls somebody: a word a shell passes on as it is.
fn is_name(name: &str) -> bool {
    let plain = |b: u8| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-';
    (1..=64).contains(&name.len()) && name.bytes().all(plain)
}

pub(crate) fn make(asked: &Asked) -> Result<Value, Failed> {
    let directory = Address::parse(&asked.directory);
    let directory =
        directory.ok_or_else(|| Failed(format!("directory {} is no address", asked.directory)))?;
    let stand_in = asked.stand_in.as_deref().map(StandIn::at).transpose()?;
    let mut held = if asked.file.exists() {
        Accounts::read(&asked.file)?
    } else {
        Accounts {
            directory: asked.directory.clone(),
            accounts: BTreeMap::new(),
        }
    };
    if held.directory != asked.directory {
        let (file, at) = (asked.file.display(), &held.directory);
        return Err(Failed(format!("the accounts of {file} are at {at}")));
    }
    let mut named = serde_json::Map::new();
    for name in &asked.names {
        if !is_name(name) {
            return Err(Failed(format!("{name:?} is no name of an account")));
        }
        if !held.accounts.contains_key(name) {
            held.accounts
                .insert(name.clone(), Account::draw(&directory)?);
        }
        let account = held.named(name)?;
        named.insert(name.clone(), account.identifier.clone().into());
    }
    // Kept before anybody else hears of them: a log whose keys are lost is
    // nobody's.
    held.keep(&asked.file)?;
    if let Some(stand_in) = stand_in {
        for name in &asked.names {
            let account = held.named(name)?;
            stand_in.holds(&account.identifier, &account.log)?;
        }
    }
    Ok(Value::Object(named))
}
