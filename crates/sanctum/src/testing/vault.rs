// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a test's gates decide of the vault.

use prima::teller::OauthBinding;

use super::*;
use crate::grants::NO_GRANT;
use crate::rows::{AskedGrant, EntryRow, EntryState};
use crate::shares::Sharing;
use crate::tables::RowsMut;
use crate::vault::{Keeping, NO_ENTRY};

impl Rights {
    /// Has `owner` keep `entry` in their vault, in the place of what they
    /// kept under its id.
    pub fn keep(&self, owner: PersonId, entry: VaultEntry) {
        lock(&self.0).vault.insert(entry.entry, (owner, entry));
    }
}

impl Keeping for Allow {
    fn entry(
        &self,
        _rows: &Rows<'_, '_>,
        athanor: AthanorId,
        entry: EntryId,
    ) -> Result<Option<VaultEntry>, Refusal> {
        let taken = lock(&self.rights.0);
        let kept = taken.vault.get(&entry);
        let kept = kept.filter(|(owner, _)| athanor_of(*owner) == athanor);
        Ok(kept.map(|(_, entry)| entry.clone()))
    }

    fn entries(
        &self,
        _rows: &Rows<'_, '_>,
        athanor: AthanorId,
    ) -> Result<Vec<VaultEntry>, Refusal> {
        let taken = lock(&self.rights.0);
        let kept = taken.vault.values();
        let kept = kept.filter(|(owner, _)| athanor_of(*owner) == athanor);
        let mut kept: Vec<_> = kept.map(|(_, entry)| entry.clone()).collect();
        kept.sort_by(|one, other| one.name.cmp(&other.name));
        Ok(kept)
    }

    fn revoke(
        &self,
        rows: &RowsMut<'_, '_>,
        athanor: AthanorId,
        entry: EntryId,
    ) -> Result<(), Refusal> {
        self.entry(rows, athanor, entry)?.ok_or(NO_ENTRY)?;
        lock(&self.rights.0).vault.remove(&entry);
        self.end_of(rows, athanor, entry)
    }

    /// Nobody is at a provider's page.
    fn waiting(
        &self,
        _by: (&Core, &AthanorRead<'_, '_>),
        _rows: &Rows<'_, '_>,
        _athanor: AthanorId,
        _session: SessionId,
        _brought: &Digest,
        _now: u64,
    ) -> Result<(EntryId, AskedGrant), Refusal> {
        Err(NO_GRANT)
    }
}

impl Keeping for Refuse {
    fn entry(
        &self,
        _rows: &Rows<'_, '_>,
        _athanor: AthanorId,
        _entry: EntryId,
    ) -> Result<Option<VaultEntry>, Refusal> {
        Err(self.why.clone())
    }

    fn entries(
        &self,
        _rows: &Rows<'_, '_>,
        _athanor: AthanorId,
    ) -> Result<Vec<VaultEntry>, Refusal> {
        Err(self.why.clone())
    }

    fn revoke(
        &self,
        _rows: &RowsMut<'_, '_>,
        _athanor: AthanorId,
        _entry: EntryId,
    ) -> Result<(), Refusal> {
        Err(self.why.clone())
    }

    fn waiting(
        &self,
        _by: (&Core, &AthanorRead<'_, '_>),
        _rows: &Rows<'_, '_>,
        _athanor: AthanorId,
        _session: SessionId,
        _brought: &Digest,
        _now: u64,
    ) -> Result<(EntryId, AskedGrant), Refusal> {
        Err(self.why.clone())
    }
}

/// `row`'s secret as no teller sealed it, for exactly what the row says.
pub(super) fn sealed(home: prima::HomeId, row: &EntryRow) -> Held {
    Held {
        binding: Box::new(Binding {
            home,
            athanor: row.athanor,
            entry: row.id,
            revision: row.revision,
            kind: row.kind,
            destination: row.destination.clone(),
            placement: row.placement.clone(),
            disclosable: row.disclosable,
            oauth: row.oauth.clone(),
        }),
        envelope: Envelope("test".to_owned()),
    }
}

/// The client every account and every client `store` keeps is. Its provider
/// is at an address, so that nothing is looked up to renew one.
fn oauth() -> OauthBinding {
    OauthBinding {
        token_endpoint: "https://93.184.215.14/token".to_owned(),
        client_id: "client-1".to_owned(),
    }
}

/// Has a home's own rows keep `entry` in `owner`'s vault, as a credential of
/// `kind` that no teller sealed. One that is not live is as a restore leaves
/// it. An account is renewed as the client an administrator keeps, once one
/// is stored.
pub async fn store(sanctum: &Sanctum, owner: PersonId, kind: CredentialKind, entry: VaultEntry) {
    let core = sanctum.core.clone();
    let kept = sanctum.core.store.write(Lane::Normal, move |tx| {
        let rows = core.rows_mut(tx);
        let athanor = rows.athanor_of(owner)?.expect("the owner is of the home");
        let row = EntryRow {
            id: entry.entry,
            athanor: athanor.id,
            name: entry.name,
            kind,
            provider: None,
            destination: entry.destination,
            placement: entry.placement,
            disclosable: entry.disclosable,
            preferred: false,
            state: if entry.live {
                EntryState::Live
            } else {
                EntryState::Suspended
            },
            revision: entry.revision,
            entered: entry.entered,
            oauth: matches!(kind, CredentialKind::Oauth | CredentialKind::OauthClient).then(oauth),
            sign_in_url: None,
            scopes: Vec::new(),
            expires_at: entry.expires_at,
            grant: None,
        };
        rows.add_entry(&row)?;
        rows.add_envelope(&sealed(core.store.home(), &row))
    });
    kept.await.expect("the credential's rows are written");
}
