// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! All a teller keeps, as it is at one moment: its floor, its keyring and
//! its operator's policy, each the text of its file. Together they are what
//! another machine's teller goes on from.

use prima::digest::encode_hex;
use prima::{HomeId, Mark};
use sha2::{Digest as _, Sha256};
use zeroize::Zeroizing;

use crate::folder::{Folder, MAX_FILE_BYTES};
use crate::keyring::Keyring;
use crate::policy::Policy;
use crate::transfer::Why;
use crate::{floor, keyring, policy};

/// The text of one file, zeroed when it is let go.
pub(crate) type Text = Zeroizing<Vec<u8>>;

/// Every file there may be, in the order they are sealed in.
pub(crate) const NAMES: [&str; 3] = [floor::FILE, keyring::FILE, policy::FILE];

pub(crate) struct Custody {
    pub(crate) floor: Text,
    pub(crate) keyring: Text,
    /// Its operator's. It alone may be missing.
    pub(crate) policy: Option<Text>,
    /// The floor's own.
    pub(crate) mark: Mark,
}

impl Custody {
    /// What `folder` keeps for `home`. The teller that holds the folder changes
    /// the floor and the keyring, and nobody else does: they are of one moment
    /// where the caller is that one and changes neither meanwhile. The policy
    /// is its operator's, and is whole or refused.
    pub(crate) fn read(folder: &Folder, home: HomeId) -> Result<Self, Why> {
        let read = |name| folder.read(name).map_err(|_| Why::UNREADABLE);
        Self::of(
            home,
            read(floor::FILE)?,
            read(keyring::FILE)?,
            read(policy::FILE)?,
        )
    }

    /// These files, if a teller of `home` would start on them: each is of a
    /// length it reads.
    pub(crate) fn of(
        home: HomeId,
        floor: Option<Text>,
        keyring: Option<Text>,
        policy: Option<Text>,
    ) -> Result<Self, Why> {
        let floor = floor.ok_or(Why::NEVER_SERVED)?;
        let served = floor::Floor::read(&floor).map_err(|_| Why::UNREADABLE)?;
        let mark = served.probe(home).map_err(|_| Why::OTHER_HOME)?;
        let mark = mark.ok_or(Why::NEVER_SERVED)?;
        let custody = Self {
            floor,
            keyring: keyring.ok_or(Why::UNREADABLE)?,
            policy,
            mark,
        };
        if custody
            .files()
            .any(|(_, text)| text.len() as u64 > MAX_FILE_BYTES)
        {
            return Err(Why::UNREADABLE);
        }
        Keyring::read(&custody.keyring).ok_or(Why::UNREADABLE)?;
        let policy = custody.policy.as_ref().map(|text| text.as_slice());
        Policy::read(policy).map_err(|_| Why::UNREADABLE)?;
        Ok(custody)
    }

    /// The text of each of `NAMES`, in their order.
    fn texts(&self) -> [Option<&Text>; 3] {
        [Some(&self.floor), Some(&self.keyring), self.policy.as_ref()]
    }

    /// The floor as it is written where the home told of no reduction. None
    /// where it did not.
    fn of_openings(&self) -> Option<Text> {
        let served = floor::Floor::read(&self.floor).ok()?;
        served.of_openings().map(Zeroizing::new)
    }

    /// Each file there is, under its name.
    pub(crate) fn files(&self) -> impl Iterator<Item = (&'static str, &Text)> {
        let named = NAMES.into_iter().zip(self.texts());
        named.filter_map(|(name, text)| Some((name, text?)))
    }

    /// Another for any change of any of the three but one, and the same for as
    /// long as there is none, whichever process says it. How often authority
    /// was taken away is left out: a home tells of that again and again, no
    /// secret is kept by it, and whoever has the files of another machine's
    /// teller has all it needs of them without. Nothing they hold is found from
    /// it: the keyring's random bytes are among what it is of.
    pub(crate) fn revision(&self) -> String {
        let mut digest = Sha256::new_with_prefix("cyfr-teller/v1/custody\n");
        let (of_openings, [_, keyring, policy]) = (self.of_openings(), self.texts());
        for text in [of_openings.as_ref().or(Some(&self.floor)), keyring, policy] {
            // None that is there is empty.
            let text = text.map_or(&[][..], |text| text.as_slice());
            digest.update((text.len() as u64).to_be_bytes());
            digest.update(text);
        }
        encode_hex(&digest.finalize()[..16])
    }
}
