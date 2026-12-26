// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The vault's operations: what is known of each credential, and the sealed
//! bytes of it.

use arca::Lane;
use prima::confirm::Unconfirmable;
use prima::task::BoxFuture;
use prima::teller::{Binding, CredentialKind, Sealed};
use prima::{AthanorId, Class, EntryId, HomeId, OpDecl, Operation, Reason, Refusal, json};

use crate::awaited::unanswered;
use crate::cards::{Also, Arguments};
use crate::gate::Found;
use crate::ops::vault::{Entry, EntryKind, EntryState as State, Listed};
use crate::ops::{
    VaultAuthorize, VaultAuthorizeAnswer, VaultHandlers, VaultIntake, VaultIntakeAnswer, VaultList,
    VaultListAnswer, VaultPut, VaultPutAnswer, VaultPutArgs, VaultRevoke, VaultRevokeAnswer,
    VaultUpdate, VaultUpdateAnswer,
};
use crate::rows::{EntryRow, EntryState};
use crate::vault::{NO_ENTRY, VAULT};
use crate::{Admitted, Core, Repeat, Sanctum, ops, shares};

/// Those of them this home does not answer.
pub(super) const AWAITED: &[&str] = &["vault.authorize", "vault.update"];

/// How many credentials one page holds.
const PAGE: usize = 32;

const NOT_YOURS: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("entry_taken"),
    "There is another credential of that name or id.",
);
const FOR_GOOD: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("credential_ended"),
    "This credential was ended for good. Add another.",
);
const NOT_NEXT: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("revision_not_next"),
    "This credential changed. Look at it again.",
);

const fn kind_of(kind: ops::vault::CredentialKind) -> CredentialKind {
    match kind {
        ops::vault::CredentialKind::ApiKey => CredentialKind::ApiKey,
        ops::vault::CredentialKind::Bundle => CredentialKind::Bundle,
        ops::vault::CredentialKind::OauthClient => CredentialKind::OauthClient,
        ops::vault::CredentialKind::Registry => CredentialKind::Registry,
        ops::vault::CredentialKind::Chat => CredentialKind::Chat,
        ops::vault::CredentialKind::Signing => CredentialKind::Signing,
    }
}

const fn kind_said(kind: CredentialKind) -> EntryKind {
    match kind {
        CredentialKind::ApiKey => EntryKind::ApiKey,
        CredentialKind::Bundle => EntryKind::Bundle,
        CredentialKind::Oauth => EntryKind::Oauth,
        CredentialKind::OauthClient => EntryKind::OauthClient,
        CredentialKind::Registry => EntryKind::Registry,
        CredentialKind::Chat => EntryKind::Chat,
        CredentialKind::Signing => EntryKind::Signing,
    }
}

/// Where a credential stands, as its person is told, or none for one that
/// is not made yet: its person is at the provider's page.
const fn state_said(state: EntryState) -> Option<State> {
    match state {
        EntryState::Live => Some(State::Live),
        EntryState::Suspended => Some(State::Suspended),
        EntryState::Revoked => Some(State::Revoked),
        EntryState::Authorizing => None,
    }
}

/// A credential as a list says it, with its hosts alone of where it goes.
fn listed(row: EntryRow) -> Option<Listed> {
    let state = state_said(row.state)?;
    let hosts = row.destination.hosts.iter();
    Some(Listed {
        entry: row.id,
        revision: row.revision,
        name: row.name,
        kind: kind_said(row.kind),
        provider: row.provider,
        hosts: hosts.map(ToString::to_string).collect(),
        disclosable: row.disclosable,
        default: row.preferred,
        state,
    })
}

/// One page of the credentials in `held`, by their ids: whichever a page ends
/// with is where the next begins, whatever they are renamed to between the
/// two.
fn page(held: Vec<EntryRow>, after: Option<EntryId>) -> VaultListAnswer {
    let mut entries: Vec<_> = held.into_iter().filter_map(listed).collect();
    entries.retain(|row| after.is_none_or(|after| row.entry > after));
    entries.sort_by_key(|row| row.entry);
    let more = entries.len() > PAGE;
    entries.truncate(PAGE);
    VaultListAnswer::Entries { entries, more }
}

/// All that is known of a credential.
fn whole(row: EntryRow) -> Option<Entry> {
    let state = state_said(row.state)?;
    Some(Entry {
        entry: row.id,
        revision: row.revision,
        name: row.name,
        kind: kind_said(row.kind),
        provider: row.provider,
        destination: row.destination,
        disclosable: row.disclosable,
        default: row.preferred,
        state,
    })
}

/// What a secret of these arguments is bound to. The binding is what the
/// call itself says: the teller opens the secret only if it was sealed for
/// exactly that, and its person signs for its digest.
fn binding(home: HomeId, athanor: AthanorId, args: &VaultPutArgs) -> Binding {
    Binding {
        home,
        athanor,
        entry: args.entry,
        revision: args.revision,
        kind: kind_of(args.kind),
        destination: args.destination.clone(),
        disclosable: args.disclosable,
        oauth: None,
    }
}

/// What a confirmation of `decl` shows beside the arguments it labels: for
/// a credential, the digest of what its secret is bound to, so that what
/// its person signs, what they saw and what is kept are one.
pub(crate) fn shown_too(
    core: &Core,
    found: &Found,
    decl: &OpDecl,
    asked: Arguments<'_>,
) -> Result<Vec<Also>, Refusal> {
    if decl.name != VaultPut::NAME {
        return Ok(Vec::new());
    }
    let unread = || crate::cards::unshowable(&Unconfirmable::PreviewMismatch);
    let written = json::write(&json::Value::Object(asked.0.clone()));
    let args: VaultPutArgs = serde_json::from_str(&written).map_err(|_| unread())?;
    let bound = binding(core.store.home(), found.athanor, &args);
    let digest = bound.digest().map_err(|_| unread())?;
    Ok(vec![Also {
        name: "binding",
        label: "Bound as",
        value: digest.to_string(),
    }])
}

impl VaultHandlers for Sanctum {
    fn authorize(
        &self,
        _call: Admitted<VaultAuthorize>,
    ) -> BoxFuture<'_, Result<VaultAuthorizeAnswer, Refusal>> {
        unanswered()
    }

    fn list(&self, call: Admitted<VaultList>) -> BoxFuture<'_, Result<VaultListAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.read(move |tx| {
            let athanor = call.enter(tx)?.athanor();
            let (rows, args) = (core.rows(tx), call.args());
            if let Some(entry) = args.entry {
                let held = rows.entry(entry)?.filter(|row| row.athanor == athanor);
                let entry = held.and_then(whole).ok_or(NO_ENTRY)?;
                return Ok(VaultListAnswer::Entry { entry });
            }
            Ok(page(rows.entries(athanor)?, args.after))
        }))
    }

    fn revoke(
        &self,
        call: Admitted<VaultRevoke>,
    ) -> BoxFuture<'_, Result<VaultRevokeAnswer, Refusal>> {
        let vault = self.vault();
        Box::pin(self.core.store.write(Lane::Control, move |tx| {
            let grant = call.enter(tx)?;
            let entry = call.args().entry;
            vault.revoke(tx, &grant, entry)?;
            Ok(VaultRevokeAnswer::Revoked { entry })
        }))
    }

    fn update(
        &self,
        _call: Admitted<VaultUpdate>,
    ) -> BoxFuture<'_, Result<VaultUpdateAnswer, Refusal>> {
        unanswered()
    }

    fn intake(
        &self,
        call: Admitted<VaultIntake>,
    ) -> BoxFuture<'_, Result<VaultIntakeAnswer, Refusal>> {
        Box::pin(async move {
            let store = &self.core.store;
            let entered = store.read(move |tx| Ok::<_, Refusal>(call.enter(tx)?.athanor()));
            let athanor = entered.await?;
            // Asked each time and never raised: the key it answers is the
            // one the teller opens with now.
            let floor = self.core.custody.hello(store.home(), None).await?;
            Ok(VaultIntakeAnswer::Intake {
                athanor,
                home: store.home(),
                kid: floor.intake.kid,
                public_key: floor.intake.public_key,
            })
        })
    }

    fn put(&self, call: Admitted<VaultPut>) -> BoxFuture<'_, Result<VaultPutAnswer, Refusal>> {
        Box::pin(async move {
            let (core, store) = (self.core.clone(), &self.core.store);
            let athanor = store.read({
                let (core, entry, revision) =
                    (core.clone(), call.args().entry, call.args().revision);
                let person = call.person();
                move |tx| {
                    let rows = core.rows(tx);
                    let athanor = rows.athanor_of(person)?.ok_or(NOT_YOURS)?;
                    next(rows.entry(entry)?.as_ref(), athanor.id, revision)?;
                    Ok::<_, Refusal>(athanor.id)
                }
            });
            let args = call.args();
            // The binding is what the call itself says. The teller opens
            // the secret only if it was sealed for exactly that.
            let binding = binding(store.home(), athanor.await?, args);
            let sealed = Sealed {
                kid: args.sealed.kid.clone(),
                enc: args.sealed.enc.clone(),
                ciphertext: args.sealed.ciphertext.clone(),
            };
            let custody = &self.core.custody;
            let envelope = custody.seal(store.generation(), binding.clone(), sealed);
            let envelope = envelope.await?;
            let stored = store.write(Lane::Normal, move |tx| {
                let grant = call.enter(tx)?;
                let rows = core.rows_mut(tx);
                let args = call.args();
                let held = rows.entry(args.entry)?;
                next(held.as_ref(), grant.athanor(), args.revision)?;
                let named = rows.entries(grant.athanor())?;
                if named
                    .iter()
                    .any(|it| it.id != args.entry && it.name == args.name)
                {
                    return Err(NOT_YOURS);
                }
                // Everything that could refuse the change has. The signature
                // is used up in the commit that makes it.
                drop(call.consume_confirmation(tx)?);
                let row = EntryRow {
                    id: args.entry,
                    athanor: grant.athanor(),
                    name: args.name.clone(),
                    kind: binding.kind,
                    provider: None,
                    destination: binding.destination.clone(),
                    disclosable: binding.disclosable,
                    preferred: held.as_ref().is_some_and(|held| held.preferred),
                    state: EntryState::Live,
                    revision: args.revision,
                    oauth: None,
                    scopes: Vec::new(),
                    expires_at: None,
                    grant: None,
                };
                if let Some(held) = &held {
                    rows.set_entry(&row)?;
                    shares::replaced(&rows, held, &row)?;
                } else {
                    rows.add_entry(&row)?;
                }
                rows.add_envelope(row.athanor, row.id, row.revision, &envelope)?;
                rows.signal(VAULT);
                Ok(VaultPutAnswer::Stored {
                    entry: row.id,
                    revision: row.revision,
                })
            });
            stored.await
        })
    }

    fn put_repeat(&self, call: Repeat<VaultPut>) -> BoxFuture<'_, Result<VaultPutAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.read(move |tx| {
            let athanor = call.read(tx).map(|rows| arca::ScopedRead::scope(&rows))?;
            let (entry, revision) = (call.args().entry, call.args().revision);
            let rows = core.rows(tx);
            let kept = rows.entry(entry)?.filter(|row| {
                prima::ScopeId::Athanor(row.athanor) == athanor && row.revision >= revision
            });
            let sealed = rows.envelope(entry, revision)?;
            match kept.zip(sealed) {
                Some(_) => Ok(VaultPutAnswer::Stored { entry, revision }),
                None => Err(Repeat::<VaultPut>::unanswerable()),
            }
        }))
    }
}

/// Whether `revision` is the one after what `athanor` holds of an entry: 1
/// for one it holds nothing of. An entry of anyone else is said to be
/// taken, and nothing more of it. One that was ended holds nothing again.
fn next(held: Option<&EntryRow>, athanor: prima::AthanorId, revision: u64) -> Result<(), Refusal> {
    match held {
        Some(row) if row.athanor != athanor => Err(NOT_YOURS),
        Some(row) if row.state == EntryState::Revoked => Err(FOR_GOOD),
        Some(row) if revision != row.revision + 1 => Err(NOT_NEXT),
        None if revision != 1 => Err(NOT_NEXT),
        Some(_) | None => Ok(()),
    }
}

#[cfg(test)]
mod tests {
    use prima::dest::{HostPattern, Method, Scheme};

    use super::*;

    fn row(number: u8, state: EntryState) -> EntryRow {
        EntryRow {
            id: EntryId::mint(u64::from(number), [number; 10]),
            athanor: AthanorId::mint(1, [1; 10]),
            // Names go the other way from ids.
            name: format!("Key {}", 200 - number),
            kind: CredentialKind::ApiKey,
            provider: None,
            destination: prima::dest::Destination {
                hosts: vec![HostPattern::parse("api.example.com").unwrap()],
                scheme: Scheme::Https,
                port: 443,
                methods: vec![Method::Post],
                paths: Vec::new(),
            },
            disclosable: false,
            preferred: false,
            state,
            revision: 1,
            oauth: None,
            scopes: Vec::new(),
            expires_at: None,
            grant: None,
        }
    }

    /// Every credential is on one page and no page is longer than it may be.
    /// One that waits for its person's return is on none.
    #[test]
    fn a_list_goes_on_where_its_last_page_ended() {
        let mut held: Vec<_> = (1..=65).rev().map(|n| row(n, EntryState::Live)).collect();
        held.push(row(70, EntryState::Authorizing));
        let (mut after, mut seen, mut pages) = (None, Vec::new(), Vec::new());
        loop {
            let VaultListAnswer::Entries { entries, more } = page(held.clone(), after) else {
                panic!("a list was asked for");
            };
            pages.push(entries.len());
            seen.extend(entries.iter().map(|row| row.entry));
            after = seen.last().copied();
            if !more {
                break;
            }
        }
        assert_eq!(pages, [32, 32, 1]);
        let all: Vec<_> = (1..=65).map(|n| row(n, EntryState::Live).id).collect();
        assert_eq!(seen, all);
    }
}
