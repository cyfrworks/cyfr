// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! All a teller keeps, as it is at one moment: its floor, its keyring and
//! its operator's policy, each the text of its file. Together they are what
//! another machine's teller goes on from.

use prima::digest::encode_hex;
use prima::{Generation, HomeId};
use sha2::{Digest as _, Sha256};
use zeroize::Zeroizing;

use crate::folder::Folder;
use crate::keyring::Keyring;
use crate::policy::Policy;
use crate::transfer::Why;
use crate::{floor, keyring, policy};

type Text = Zeroizing<Vec<u8>>;

pub(crate) struct Custody {
    pub(crate) floor: Text,
    pub(crate) keyring: Text,
    pub(crate) policy: Option<Text>,
    /// The floor's own.
    pub(crate) generation: Generation,
}

impl Custody {
    /// What `folder` keeps for `home`. The teller that holds the folder changes
    /// the floor and the keyring, and nobody else does: they are of one moment
    /// where the caller is that one and changes neither meanwhile. The policy
    /// is its operator's, and is whole or refused.
    pub(crate) fn read(folder: &Folder, home: HomeId) -> Result<Self, Why> {
        let read = |name| folder.read(name).map_err(|_| Why::UNREADABLE);
        let floor = read(floor::FILE)?.ok_or(Why::NEVER_SERVED)?;
        let keyring = read(keyring::FILE)?.ok_or(Why::UNREADABLE)?;
        Self::of(home, floor, keyring, read(policy::FILE)?)
    }

    /// These files, if a teller of `home` would start on each.
    pub(crate) fn of(
        home: HomeId,
        floor: Text,
        keyring: Text,
        policy: Option<Text>,
    ) -> Result<Self, Why> {
        let served = floor::Floor::read(&floor).map_err(|_| Why::UNREADABLE)?;
        let generation = served.probe(home).map_err(|_| Why::OTHER_HOME)?;
        let generation = generation.ok_or(Why::NEVER_SERVED)?;
        Keyring::read(&keyring).ok_or(Why::UNREADABLE)?;
        let text = policy.as_ref().map(|text| text.as_slice());
        Policy::read(text).map_err(|_| Why::UNREADABLE)?;
        Ok(Self {
            floor,
            keyring,
            policy,
            generation,
        })
    }

    /// Another for any change of any of the three, and the same for as long as
    /// there is none, whichever process says it. Nothing they hold is found
    /// from it: the keyring's random bytes are among what it is of.
    pub(crate) fn revision(&self) -> String {
        let mut digest = Sha256::new_with_prefix("cyfr-teller/v1/custody\n");
        for text in [Some(&self.floor), Some(&self.keyring), self.policy.as_ref()] {
            // None that is there is empty.
            let text = text.map_or(&[][..], |text| text.as_slice());
            digest.update((text.len() as u64).to_be_bytes());
            digest.update(text);
        }
        encode_hex(&digest.finalize()[..16])
    }
}
