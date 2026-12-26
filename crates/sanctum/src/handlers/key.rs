// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The keys that act as their person.

use arca::{Lane, StoreError};
use prima::digest::Digest;
use prima::op::Effect;
use prima::task::BoxFuture;
use prima::{Class, Reason, Refusal, StandingId, b64};

use crate::authority::{EFFECTS, StandingKind};
use crate::entropy;
use crate::ops::key::{CeilingItem, Key, KeyReason, KeyState};
use crate::ops::{
    KeyCreate, KeyCreateAnswer, KeyHandlers, KeyList, KeyListAnswer, KeyRevoke, KeyRevokeAnswer,
};
use crate::rows::{ApiKeyRow, StandingRow, StandingState};
use crate::standings::{ATHANOR_ARCHIVED, PAUSED, PERSON_DENIED, RESTORE};
use crate::{Admitted, Sanctum};

/// Those of them this home does not answer.
pub(super) const AWAITED: &[&str] = &[];

/// The most keys one listing says, and so the most a person has at once.
const MAX_KEYS: usize = 256;
/// How many random bytes a key's token is.
const TOKEN_BYTES: usize = 32;

const NO_KEY: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("key_not_found"),
    "There is no such key of yours.",
);
const NO_MORE_KEYS: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("too_many_keys"),
    "You have as many keys as you can. End one first.",
);

const fn effect_of(item: CeilingItem) -> Effect {
    match item {
        CeilingItem::Read => Effect::Read,
        CeilingItem::Write => Effect::Write,
        CeilingItem::Execute => Effect::Execute,
        CeilingItem::Destructive => Effect::Destructive,
        CeilingItem::External => Effect::External,
    }
}

const fn item_of(effect: Effect) -> CeilingItem {
    match effect {
        Effect::Read => CeilingItem::Read,
        Effect::Write => CeilingItem::Write,
        Effect::Execute => CeilingItem::Execute,
        Effect::Destructive => CeilingItem::Destructive,
        Effect::External => CeilingItem::External,
    }
}

/// Why a key is suspended, as its person is told. No key waits for a chat.
fn reason_of(reason: &str) -> Result<KeyReason, Refusal> {
    match reason {
        PAUSED => Ok(KeyReason::Paused),
        RESTORE => Ok(KeyReason::Restore),
        PERSON_DENIED => Ok(KeyReason::PersonDenied),
        ATHANOR_ARCHIVED => Ok(KeyReason::AthanorArchived),
        _ => Err(StoreError::Corrupt {
            statement: "STANDING",
        }
        .into()),
    }
}

fn listed(key: ApiKeyRow, standing: StandingRow) -> Result<Key, Refusal> {
    let (state, reason) = match &standing.state {
        StandingState::Active => (KeyState::Active, None),
        StandingState::Suspended(reason) => (KeyState::Suspended, Some(reason_of(reason)?)),
        StandingState::Revoked => (KeyState::Revoked, None),
    };
    Ok(Key {
        key: key.standing,
        label: key.label,
        made_at: standing.made_at,
        may: standing.effects.into_iter().map(item_of).collect(),
        reason,
        state,
    })
}

impl KeyHandlers for Sanctum {
    fn create(&self, call: Admitted<KeyCreate>) -> BoxFuture<'_, Result<KeyCreateAnswer, Refusal>> {
        Box::pin(async move {
            let mut drawn = entropy::bytes::<TOKEN_BYTES>()?;
            let token = b64::encode_url(&drawn);
            drawn.fill(0);
            // What is kept of the token. It is said in the answer, and
            // nowhere else ever.
            let hash = Digest::of(token.as_bytes());
            let id = entropy::bytes()?;
            let core = self.core.clone();
            let made = self.core.store.write(Lane::Normal, move |tx| {
                let athanor = call.enter(tx)?.athanor();
                let (rows, now) = (core.rows_mut(tx), tx.now().0);
                let held = rows.standings_of(athanor)?;
                let held = held.iter().filter(|row| {
                    row.kind == StandingKind::Key && row.state != StandingState::Revoked
                });
                if held.count() >= MAX_KEYS {
                    return Err(NO_MORE_KEYS);
                }
                // Everything that could refuse the key has. The signature is
                // used up in the commit that makes it.
                drop(call.consume_confirmation(tx)?);
                let args = call.args();
                let chosen: Vec<_> = args.may.iter().copied().map(effect_of).collect();
                let may = EFFECTS.into_iter().filter(|effect| chosen.contains(effect));
                let standing = StandingRow {
                    id: StandingId::mint(now, id),
                    athanor,
                    kind: StandingKind::Key,
                    state: StandingState::Active,
                    effects: may.collect(),
                    signing: None,
                    rev: 1,
                    made_at: now,
                };
                rows.add_standing(&standing)?;
                rows.add_api_key(&ApiKeyRow {
                    standing: standing.id,
                    athanor,
                    token: hash,
                    label: args.label.clone(),
                })?;
                Ok(standing.id)
            });
            Ok(KeyCreateAnswer::Created {
                key: made.await?,
                token,
            })
        })
    }

    /// Every key that has not ended, and of those that have the ones made
    /// last, as far as one listing goes: in the order they were made.
    fn list(&self, call: Admitted<KeyList>) -> BoxFuture<'_, Result<KeyListAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.read(move |tx| {
            let athanor = call.enter(tx)?.athanor();
            let rows = core.rows(tx);
            let mut keys = Vec::new();
            for key in rows.api_keys_of(athanor)? {
                let standing = rows.standing(key.standing)?.ok_or(NO_KEY)?;
                keys.push(listed(key, standing)?);
            }
            let mut over = keys.len().saturating_sub(MAX_KEYS);
            keys.retain(|key| {
                let left_out = over > 0 && key.state == KeyState::Revoked;
                over -= usize::from(left_out);
                !left_out
            });
            Ok(KeyListAnswer::Keys { keys })
        }))
    }

    fn revoke(&self, call: Admitted<KeyRevoke>) -> BoxFuture<'_, Result<KeyRevokeAnswer, Refusal>> {
        let (core, standings) = (self.core.clone(), self.standings());
        Box::pin(self.core.store.write(Lane::Control, move |tx| {
            let (grant, key) = (call.enter(tx)?, call.args().key);
            let theirs = |row: &ApiKeyRow| row.athanor == grant.athanor();
            let held = core.rows(tx).api_key(key)?.filter(theirs);
            held.ok_or(NO_KEY)?;
            standings.revoke(tx, &grant, key)?;
            Ok(KeyRevokeAnswer::Revoked { key })
        }))
    }
}
