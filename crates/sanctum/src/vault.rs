// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The vault: what is known of each credential, and the sealed bytes of
//! it. Nothing here opens one, and nothing reads a secret back: an
//! envelope leaves only for the teller, through `Custody`.

use std::sync::Arc;

use arca::{Access, AthanorGrant, Head, Tx, WriteTx};
use prima::dest::Destination;
use prima::{AthanorId, Class, EntryId, Reason, Refusal};

use crate::Core;
use crate::live::Live;
use crate::rows::{EntryRow, EntryState, Subject};
use crate::shares::Sharing;
use crate::tables::{Rows, RowsMut};

/// Rises when a credential is stored, is changed or ends.
pub(crate) const VAULT: Head = Head::new("sanctum.vault.changed");

/// A credential of someone else's and one that never was, said alike.
pub(crate) const NO_ENTRY: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("credential_not_found"),
    "There is no such credential in your vault.",
);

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

    /// The entry, if `owner`'s athanor has it. One that ended is there no
    /// more, and one whose person is still at its provider's page is not
    /// there yet. Whoever entered by a share finds none.
    pub fn entry<'x>(
        &self,
        tx: &impl Tx<'x>,
        owner: &AthanorGrant<'x>,
        entry: EntryId,
    ) -> Result<Option<VaultEntry>, Refusal> {
        if owner.access() != Access::Own {
            return Ok(None);
        }
        let core = &self.core;
        core.judge.entry(&core.rows(tx), owner.athanor(), entry)
    }

    /// Every entry of `owner`'s athanor, by name: those `entry` finds.
    pub fn entries<'x>(
        &self,
        tx: &impl Tx<'x>,
        owner: &AthanorGrant<'x>,
    ) -> Result<Vec<VaultEntry>, Refusal> {
        if owner.access() != Access::Own {
            return Ok(Vec::new());
        }
        let core = &self.core;
        core.judge.entries(&core.rows(tx), owner.athanor())
    }

    /// Ends the entry for good, with its shares and every standing answer
    /// that names it. One that ended already stays so.
    pub fn revoke<'x>(
        &self,
        tx: &WriteTx<'x>,
        owner: &AthanorGrant<'x>,
        entry: EntryId,
    ) -> Result<(), Refusal> {
        if owner.access() != Access::Own {
            return Err(NO_ENTRY);
        }
        let core = &self.core;
        core.judge
            .revoke(&core.rows_mut(tx), owner.athanor(), entry)
    }
}

/// What is decided of the vault.
pub(crate) trait Keeping: Send + Sync {
    /// The entry, if `athanor` has it (`Vault::entry`).
    fn entry(
        &self,
        rows: &Rows<'_, '_>,
        athanor: AthanorId,
        entry: EntryId,
    ) -> Result<Option<VaultEntry>, Refusal>;

    /// Every entry of `athanor`, by name (`Vault::entries`).
    fn entries(&self, rows: &Rows<'_, '_>, athanor: AthanorId) -> Result<Vec<VaultEntry>, Refusal>;

    /// Ends an entry of `athanor` for good (`Vault::revoke`).
    fn revoke(
        &self,
        rows: &RowsMut<'_, '_>,
        athanor: AthanorId,
        entry: EntryId,
    ) -> Result<(), Refusal>;
}

/// What is known of the credential of `row`, or none for one that is not
/// there to use or to give back.
fn known(row: EntryRow) -> Option<VaultEntry> {
    let live = match row.state {
        EntryState::Live => true,
        EntryState::Suspended => false,
        EntryState::Revoked | EntryState::Authorizing => return None,
    };
    Some(VaultEntry {
        entry: row.id,
        revision: row.revision,
        name: row.name,
        destination: row.destination,
        disclosable: row.disclosable,
        live,
    })
}

impl Keeping for Live {
    fn entry(
        &self,
        rows: &Rows<'_, '_>,
        athanor: AthanorId,
        entry: EntryId,
    ) -> Result<Option<VaultEntry>, Refusal> {
        let held = rows.entry(entry)?.filter(|row| row.athanor == athanor);
        Ok(held.and_then(known))
    }

    fn entries(&self, rows: &Rows<'_, '_>, athanor: AthanorId) -> Result<Vec<VaultEntry>, Refusal> {
        Ok(rows
            .entries(athanor)?
            .into_iter()
            .filter_map(known)
            .collect())
    }

    fn revoke(
        &self,
        rows: &RowsMut<'_, '_>,
        athanor: AthanorId,
        entry: EntryId,
    ) -> Result<(), Refusal> {
        let held = rows.entry(entry)?.filter(|row| row.athanor == athanor);
        let mut row = held.ok_or(NO_ENTRY)?;
        if row.state == EntryState::Revoked {
            return Ok(());
        }
        // Whoever is at its provider's page comes back to nothing.
        (row.state, row.preferred, row.grant) = (EntryState::Revoked, false, None);
        rows.set_entry(&row)?;
        self.end_of(rows, athanor, &Subject::Entry(entry))?;
        rows.drop_answers_by_entry(entry)?;
        rows.signal(VAULT);
        Ok(())
    }
}
