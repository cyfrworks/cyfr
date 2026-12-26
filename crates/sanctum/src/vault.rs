// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The vault: what is known of each credential, and the sealed bytes of
//! it. Nothing here opens one, and nothing reads a secret back: an
//! envelope leaves only for the teller, through `Custody`.

use std::sync::Arc;

use arca::{AthanorGrant, Tx, WriteTx};
use prima::dest::Destination;
use prima::{EntryId, Refusal};

use crate::Core;
use crate::live::Live;

/// What is known of one credential.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VaultEntry {
    pub entry: EntryId,
    pub revision: u64,
    pub name: String,
    /// Everywhere it may be sent.
    pub destination: Destination,
    /// Whether code may ever be shown it.
    pub disclosable: bool,
    /// Whether it may be attached now. One that a restore suspended waits
    /// for its person to give it back.
    pub live: bool,
}

pub struct Vault {
    core: Arc<Core>,
}

impl Vault {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        Self { core }
    }

    /// The entry, if `owner`'s athanor has it.
    pub fn entry<'x>(
        &self,
        tx: &impl Tx<'x>,
        owner: &AthanorGrant<'x>,
        entry: EntryId,
    ) -> Result<Option<VaultEntry>, Refusal> {
        todo!()
    }

    /// Every entry of `owner`'s athanor, by name.
    pub fn entries<'x>(
        &self,
        tx: &impl Tx<'x>,
        owner: &AthanorGrant<'x>,
    ) -> Result<Vec<VaultEntry>, Refusal> {
        todo!()
    }

    /// Ends the entry for good, with its shares and every standing answer
    /// that names it.
    pub fn revoke<'x>(
        &self,
        tx: &WriteTx<'x>,
        owner: &AthanorGrant<'x>,
        entry: EntryId,
    ) -> Result<(), Refusal> {
        todo!()
    }
}

/// What is decided of the vault.
pub(crate) trait Keeping: Send + Sync {}

impl Keeping for Live {}
