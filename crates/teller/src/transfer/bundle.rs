// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A teller's files sealed to the key that waits for them. What the bundle
//! says of itself in the clear is what it is sealed for: whoever carries it
//! reads whose it is and of which opening, and changes neither.

use std::borrow::Cow;

use prima::teller::IntakeKey;
use prima::{Generation, HomeId, b64, jcs, json};
use serde::{Deserialize, Serialize};
use zeroize::Zeroizing;

use super::{Move, Why};
use crate::custody::Custody;
use crate::disclose::written;
use crate::hybrid::{self, Use, draws};
use crate::keyring::Intake;

const VERSION: u64 = 1;

/// The most the files span together, as they are sealed.
const MAX_PLAINTEXT_BYTES: usize = 2 * 1024 * 1024;
/// More than a bundle of that spans: base64 has 4 characters for 3 bytes.
pub(crate) const MAX_BYTES: usize = 3 * 1024 * 1024;

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Bundle {
    v: u64,
    home: HomeId,
    transfer: String,
    /// The key it is sealed to.
    kid: String,
    /// The floor's, by which a carrier tells a bundle from a later one.
    generation: Generation,
    enc: String,
    ciphertext: String,
}

/// What is sealed: each file's text as it is, under the file's name.
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Files<'a> {
    floor: Cow<'a, str>,
    #[serde(rename = "keyring.json")]
    keyring: Cow<'a, str>,
    #[serde(rename = "policy.json", skip_serializing_if = "Option::is_none")]
    policy: Option<Cow<'a, str>>,
}

/// The files as they are sealed.
fn plaintext(custody: &Custody) -> Result<Zeroizing<Vec<u8>>, Why> {
    let text = |bytes| std::str::from_utf8(bytes).map_err(|_| Why::UNREADABLE);
    let policy = custody.policy.as_ref().map(|it| text(it)).transpose()?;
    let files = Files {
        floor: text(&custody.floor)?.into(),
        keyring: text(&custody.keyring)?.into(),
        policy: policy.map(Cow::from),
    };
    written(&files, MAX_PLAINTEXT_BYTES).map_err(|_| Why::TOO_LARGE)
}

impl Bundle {
    /// What it says of itself, which it is bound to.
    fn aad(&self) -> Result<String, Why> {
        let bound = json::object([
            ("v", self.v.into()),
            ("home", self.home.as_str().into()),
            ("transfer", self.transfer.as_str().into()),
            ("kid", self.kid.as_str().into()),
            ("generation", self.generation.get().into()),
        ]);
        jcs::canonical(&bound).map_err(|_| Why::BUNDLE_UNOPENED)
    }

    /// `custody` sealed to `to`, if that is what its name is of.
    pub(crate) fn seal(custody: &Custody, of: Move<'_>, to: &IntakeKey) -> Result<Self, Why> {
        let point = b64::decode_url(&to.public_key);
        let point = point.filter(|point| Intake::name(point) == to.kid);
        let point = point.ok_or(Why::NO_RECIPIENT)?;
        let mut bundle = Self {
            v: VERSION,
            home: of.0,
            transfer: of.1.to_owned(),
            kid: to.kid.clone(),
            generation: custody.generation,
            enc: String::new(),
            ciphertext: String::new(),
        };
        let (info, aad) = (Use::Transfer.info(&to.kid), bundle.aad()?);
        let plaintext = plaintext(custody)?;
        let sealed = hybrid::seal(&mut draws(), &point, &info, aad.as_bytes(), &plaintext);
        let (enc, ciphertext) = sealed.ok_or(Why::NO_RECIPIENT)?;
        (bundle.enc, bundle.ciphertext) = (b64::encode_url(&enc), b64::encode_url(&ciphertext));
        Ok(bundle)
    }

    /// The files the bundle `text` holds, if it is of this move, was sealed to
    /// `key` and each is what a teller starts on.
    pub(crate) fn open(text: &[u8], key: &Intake, of: Move<'_>) -> Result<Custody, Why> {
        let bundle: Self = serde_json::from_slice(text).map_err(|_| Why::BUNDLE_UNOPENED)?;
        if bundle.home != of.0 {
            return Err(Why::OTHER_HOME);
        }
        bundle.opened(key, of.1).ok_or(Why::BUNDLE_UNOPENED)
    }

    fn opened(&self, key: &Intake, transfer: &str) -> Option<Custody> {
        if (self.v, &*self.transfer, &self.kid) != (VERSION, transfer, &key.kid) {
            return None;
        }
        let sealed = (
            &*b64::decode_url(&self.enc)?,
            &*b64::decode_url(&self.ciphertext)?,
        );
        let info = Use::Transfer.info(&key.kid);
        let opened = hybrid::open(&key.private, &info, self.aad().ok()?.as_bytes(), sealed)?;
        let opened = opened.expose_secret();
        if opened.len() > MAX_PLAINTEXT_BYTES {
            return None;
        }
        let files: Files<'_> = serde_json::from_slice(opened).ok()?;
        let kept = |text: Cow<'_, str>| Zeroizing::new(text.into_owned().into_bytes());
        let (floor, keyring, policy) = (files.floor, files.keyring, files.policy.map(kept));
        let custody = Custody::of(self.home, kept(floor), kept(keyring), policy).ok()?;
        (custody.generation == self.generation).then_some(custody)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    impl Bundle {
        /// What this bundle is bound to, and `custody` as it is sealed.
        pub(crate) fn bound_and_sealed(&self, custody: &Custody) -> (String, String) {
            let plain = plaintext(custody).unwrap().to_vec();
            (self.aad().unwrap(), String::from_utf8(plain).unwrap())
        }
    }
}
