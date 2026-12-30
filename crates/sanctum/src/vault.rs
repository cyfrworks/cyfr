// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The vault: what is known of each credential, and the sealed bytes of
//! it. Nothing here opens one, and nothing reads a secret back: an
//! envelope leaves only for the teller, through `Custody`.

use std::collections::BTreeSet;
use std::sync::Arc;

use arca::{Access, AthanorGrant, Head, Tx, WriteTx};
use prima::dest::Destination;
use prima::digest::Digest;
use prima::placement::Placement;
use prima::teller::{CredentialKind, Held};
use prima::{AthanorId, Class, EntryId, Reason, Refusal};

use crate::Core;
use crate::grants;
use crate::live::Live;
use crate::rows::{AskedGrant, EntryRow, EntryState, Kept, Subject};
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

pub(crate) const NOT_YOURS: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("entry_taken"),
    "There is another credential of that name or id.",
);
const FOR_GOOD: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("credential_ended"),
    "This credential was ended for good. Add another.",
);
pub(crate) const NOT_NEXT: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("revision_not_next"),
    "This credential changed. Look at it again.",
);

const PLACED_WRONGLY: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("placement_refused"),
    "A credential of this kind does not go there in a request.",
);
const PLACED_NOWHERE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("placement_unsaid"),
    "Say where in a request this credential goes.",
);
const SEEN_BY_NONE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("bundle_not_disclosable"),
    "Only code uses a credential of several parts. Let code see it, or store each part by itself.",
);

/// Whether `revision` is the one after what `athanor` holds of an entry: 1
/// for one it holds nothing of, as of one whose person is at its provider's
/// page. Of an entry of anyone else it holds nothing, and no revision is
/// the next: whoever names one is told what they are of an id nobody has.
/// One that was ended holds nothing again.
pub(crate) fn next(
    held: Option<&EntryRow>,
    athanor: AthanorId,
    revision: u64,
) -> Result<(), Refusal> {
    let last = match held {
        Some(row) if row.athanor != athanor => return Err(NOT_NEXT),
        Some(row) => match row.state {
            EntryState::Revoked => return Err(FOR_GOOD),
            EntryState::Authorizing => 0,
            EntryState::Live | EntryState::Suspended => row.revision,
        },
        None => 0,
    };
    (revision == last + 1).then_some(()).ok_or(NOT_NEXT)
}

/// Whether `entry` of `athanor` may be called `name`: no other that has not
/// ended is. One that is not made yet holds no name.
pub(crate) fn free(
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    entry: EntryId,
    name: &str,
) -> Result<(), Refusal> {
    let holds = |row: &EntryRow| match row.state {
        EntryState::Live | EntryState::Suspended => row.id != entry && row.name == name,
        EntryState::Revoked | EntryState::Authorizing => false,
    };
    let taken = rows.entries(athanor)?.iter().any(holds);
    (!taken).then_some(()).ok_or(NOT_YOURS)
}

/// Forgets the accounts of `athanor` that were never made and stand in the
/// way of `entry` being called `name`, and those whose person did not come
/// back in time.
pub(crate) fn make_room(
    rows: &RowsMut<'_, '_>,
    athanor: AthanorId,
    entry: EntryId,
    name: &str,
    now: u64,
) -> Result<(), Refusal> {
    let over = |row: &EntryRow| {
        let late = row.grant.as_ref().is_none_or(|it| now >= it.expires_at);
        row.state == EntryState::Authorizing && row.id != entry && (row.name == name || late)
    };
    let all = rows.entries(athanor)?.into_iter();
    all.filter(over)
        .try_for_each(|row| Ok(rows.drop_entry(row.id)?))
}

/// Fails unless a credential of `kind` may be bound to go in `placement`: one
/// that goes in requests says where, and one that goes in none says nothing.
/// A key that code may see is of use to it without. A bundle goes in none, and
/// is of use to code alone.
pub(crate) fn is_placed(
    kind: CredentialKind,
    placement: Option<&Placement>,
    disclosable: bool,
) -> Result<(), Refusal> {
    let needs_none = match kind {
        CredentialKind::OauthClient | CredentialKind::Signing => true,
        CredentialKind::ApiKey => disclosable,
        CredentialKind::Bundle if !disclosable => return Err(SEEN_BY_NONE),
        CredentialKind::Bundle => true,
        CredentialKind::Oauth | CredentialKind::Registry | CredentialKind::Chat => false,
    };
    match placement {
        Some(placement) if placement.takes(kind) => Ok(()),
        Some(_) => Err(PLACED_WRONGLY),
        None if needs_none => Ok(()),
        None => Err(PLACED_NOWHERE),
    }
}

/// Keeps `sealed` as what its entry holds from here on, and deletes the
/// envelopes of the athanor's that this leaves nobody to read. The entry's
/// row is of that revision already.
pub(crate) fn keep(rows: &RowsMut<'_, '_>, sealed: &Held) -> Kept<()> {
    rows.add_envelope(sealed)?;
    drop_unread(rows, sealed.binding.athanor)
}

/// Deletes every envelope of `athanor`'s that was replaced and that nobody
/// it was disclosed to reads any more.
pub(crate) fn drop_unread(rows: &RowsMut<'_, '_>, athanor: AthanorId) -> Kept<()> {
    let read = rows.disclosures(athanor)?.into_iter();
    let read: BTreeSet<_> = read.map(|it| (it.entry, it.revision)).collect();
    for (entry, revision) in rows.envelopes(athanor)? {
        let current = rows.entry(entry)?.map(|entry| entry.revision);
        let replaced = current.is_some_and(|current| revision < current);
        if replaced && !read.contains(&(entry, revision)) {
            rows.drop_envelope(entry, revision)?;
        }
    }
    Ok(())
}

/// What is known of one credential.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VaultEntry {
    pub entry: EntryId,
    pub revision: u64,
    pub name: String,
    /// Everywhere it may be sent.
    pub destination: Destination,
    /// The one place of a request it goes in, or none for one that goes in
    /// no request.
    pub placement: Option<Placement>,
    /// Whether code may ever be shown it.
    pub disclosable: bool,
    /// Whether it may be attached now. One that a restore suspended waits
    /// for its person to give it back.
    pub live: bool,
    /// The revision its person last entered it as, or authorized or narrowed
    /// it as. From one of these to the next it is the same credential,
    /// however often the home renewed its tokens.
    pub entered: u64,
    /// Until when the token of an account is good, in Unix milliseconds. None
    /// for one whose provider does not say, and for anything else.
    pub expires_at: Option<u64>,
}

pub struct Vault {
    pub(crate) core: Arc<Core>,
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

    /// Ends the entry for good, with its shares, every standing answer that
    /// names it and all that was sealed of it: nothing the home keeps opens
    /// it again. One that ended already stays so.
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

    /// The account of `athanor` that waits at `now` for what hashes to
    /// `brought`, and what its person asked for (`Vault::connect`).
    /// Whatever waits for nobody, or for somebody else, is refused alike.
    fn waiting(
        &self,
        rows: &Rows<'_, '_>,
        athanor: AthanorId,
        brought: &Digest,
        now: u64,
    ) -> Result<(EntryId, AskedGrant), Refusal>;
}

/// What is known of the credential of `row`, or none for one that is not
/// there to use or to give back.
pub(crate) fn known(row: EntryRow) -> Option<VaultEntry> {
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
        placement: row.placement,
        disclosable: row.disclosable,
        live,
        entered: row.entered,
        expires_at: row.expires_at,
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
        // Whoever was shown it stays written, and is masked no more: what
        // they still write is refused (`Kept::disclosed`).
        rows.drop_envelopes(entry)?;
        self.end_of(rows, athanor, &Subject::Entry(entry))?;
        rows.drop_answers_by_entry(entry)?;
        rows.signal(VAULT);
        Ok(())
    }

    fn waiting(
        &self,
        rows: &Rows<'_, '_>,
        athanor: AthanorId,
        brought: &Digest,
        now: u64,
    ) -> Result<(EntryId, AskedGrant), Refusal> {
        grants::waiting(rows, athanor, brought, now)
    }
}
