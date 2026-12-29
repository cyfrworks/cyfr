// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! All a teller keeps, as it is at one moment: its floor, its keyring and
//! its operator's policy, each the text of its file. Together they are what
//! another machine's teller goes on from.

use std::collections::BTreeMap;

use prima::digest::encode_hex;
use prima::{Generation, HomeId};
use sha2::{Digest as _, Sha256};
use zeroize::Zeroizing;

use crate::folder::{Folder, MAX_FILE_BYTES};
use crate::keyring::Keyring;
use crate::policy::Policy;
use crate::transfer::Why;
use crate::{floor, keyring, policy};

/// The text of each file by its name, in the order it is sealed in.
pub(crate) type Files = BTreeMap<String, Zeroizing<Vec<u8>>>;

/// Every file there may be. The policy alone may be missing.
const NAMES: [&str; 3] = [floor::FILE, keyring::FILE, policy::FILE];

pub(crate) struct Custody {
    pub(crate) files: Files,
    /// The floor's own.
    pub(crate) generation: Generation,
}

impl Custody {
    /// What `folder` keeps for `home`. The teller that holds the folder changes
    /// the floor and the keyring, and nobody else does: they are of one moment
    /// where the caller is that one and changes neither meanwhile. The policy
    /// is its operator's, and is whole or refused.
    pub(crate) fn read(folder: &Folder, home: HomeId) -> Result<Self, Why> {
        let mut files = Files::new();
        for name in NAMES {
            let text = folder.read(name).map_err(|_| Why::UNREADABLE)?;
            files.extend(text.map(|text| (name.to_owned(), text)));
        }
        Self::of(home, files)
    }

    /// These files, if a teller of `home` would start on them: each is one it
    /// has, of a length it reads.
    pub(crate) fn of(home: HomeId, files: Files) -> Result<Self, Why> {
        let is_its_own = |(name, text): (&String, &Zeroizing<Vec<u8>>)| {
            NAMES.contains(&name.as_str()) && text.len() as u64 <= MAX_FILE_BYTES
        };
        let text = |name| files.get(name).map(|text| text.as_slice());
        let served = floor::Floor::read(text(floor::FILE).ok_or(Why::NEVER_SERVED)?);
        let generation = served.map_err(|_| Why::UNREADABLE)?.probe(home);
        let generation = generation.map_err(|_| Why::OTHER_HOME)?;
        let generation = generation.ok_or(Why::NEVER_SERVED)?;
        let reads = files.iter().all(is_its_own)
            && text(keyring::FILE).and_then(Keyring::read).is_some()
            && Policy::read(text(policy::FILE)).is_ok();
        let custody = Self { files, generation };
        reads.then_some(custody).ok_or(Why::UNREADABLE)
    }

    /// Another for any change of any of the three, and the same for as long as
    /// there is none, whichever process says it. Nothing they hold is found
    /// from it: the keyring's random bytes are among what it is of.
    pub(crate) fn revision(&self) -> String {
        let mut digest = Sha256::new_with_prefix("cyfr-teller/v1/custody\n");
        for name in NAMES {
            // None that is there is empty.
            let text = self.files.get(name).map_or(&[][..], |text| text);
            digest.update((text.len() as u64).to_be_bytes());
            digest.update(text);
        }
        encode_hex(&digest.finalize()[..16])
    }
}
