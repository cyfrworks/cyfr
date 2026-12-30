// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Shares: what one person lets others use.

use arca::{Lane, ScopedRead as _};
use prima::digest::Digest;
use prima::task::BoxFuture;
use prima::{AthanorId, Class, PersonId, Reason, Refusal, ScopeId, ShareId};

use crate::gate::CallKey;
use crate::ops::share::{
    Audience as Named, AudienceEveryone, Caps, Offered, Share, ShareListUsesUsesItem, ShareState,
};
use crate::ops::{
    ShareAudience, ShareAudienceAnswer, ShareCreate, ShareCreateAnswer, ShareHandlers, ShareList,
    ShareListAnswer, ShareRevoke, ShareRevokeAnswer,
};
use crate::people::Belief;
use crate::rows::{Audience, ShareRow};
use crate::shares::{self, NOT_SHARED};
use crate::tables::Rows;
use crate::{Admitted, Core, Repeat, Sanctum, entropy};

/// How many shares one page holds, those a person made and those others
/// made together.
const PAGE: usize = 100;
/// The most people one answer says the uses of.
const MOST_USERS: usize = 1_000;

const ENDED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("share_ended"),
    "This is shared no more. Share it again instead.",
);

pub(crate) const fn audience_of(named: &Named) -> Audience {
    match named {
        Named::Person(person) => Audience::Person(*person),
        Named::Thread(thread) => Audience::Thread(*thread),
        Named::Everyone(AudienceEveryone {}) => Audience::Everyone,
    }
}

const fn named(audience: Audience) -> Named {
    match audience {
        Audience::Person(person) => Named::Person(person),
        Audience::Thread(thread) => Named::Thread(thread),
        Audience::Everyone => Named::Everyone(AudienceEveryone {}),
    }
}

/// The random part of the id of the share a call makes. A call with a key
/// has its own, so that whoever makes it again is told of the share its
/// first made (`made`).
fn drawn(key: Option<&CallKey>) -> Result<[u8; 10], Refusal> {
    match key {
        None => entropy::bytes(),
        Some(key) => {
            let of = format!("share.create\n{}\n{}", key.person(), key.key());
            let digest = Digest::of(of.as_bytes());
            let mut drawn = [0; 10];
            drawn.copy_from_slice(&digest.as_bytes()[..10]);
            Ok(drawn)
        }
    }
}

/// The share of `athanor` that the call of `key` made, if one did.
fn made(
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    key: &CallKey,
) -> Result<Option<ShareId>, Refusal> {
    let drawn = drawn(Some(key))?;
    let mut shares = rows.shares_of(athanor)?.into_iter();
    let found = shares.find(|row| row.id == ShareId::mint(row.made_at, drawn));
    Ok(found.map(|row| row.id))
}

/// The share `athanor` made. One of anyone else's is not there.
fn own(rows: &Rows<'_, '_>, athanor: AthanorId, share: ShareId) -> Result<ShareRow, Refusal> {
    let row = rows.share(share)?.filter(|row| row.athanor == athanor);
    row.ok_or(NOT_SHARED)
}

/// A share as its owner is shown it.
fn shown(rows: &Rows<'_, '_>, row: ShareRow, day: u64) -> Result<Share, Refusal> {
    let today = rows.share_uses(row.id, day)?;
    Ok(Share {
        share: row.id,
        subject: row.subject.to_string(),
        audience: named(row.audience),
        caps: Caps {
            each_person: row.cap_each,
            everyone: row.cap_all,
        },
        state: if row.live {
            ShareState::Live
        } else {
            ShareState::Revoked
        },
        used_today: today.iter().map(|used| used.uses).sum(),
    })
}

/// One page of what `person` shares and of what is shared with them, in the
/// order of the shares' ids: the last of either is what the next page is
/// after.
fn page(
    rows: &Rows<'_, '_>,
    belief: Belief,
    (person, athanor): (PersonId, AthanorId),
    after: Option<ShareId>,
    day: u64,
) -> Result<ShareListAnswer, Refusal> {
    let own = rows.shares_of(athanor)?.into_iter().map(|row| (row, None));
    let offered = shares::offered_to(rows, belief, person)?.into_iter();
    let offered = offered.map(|(row, owner)| (row, Some(owner.person)));
    let mut all: Vec<_> = own.chain(offered).collect();
    all.retain(|(row, _)| after.is_none_or(|after| row.id > after));
    all.sort_by_key(|(row, _)| row.id);
    let more = all.len() > PAGE;
    let (mut yours, mut offered) = (Vec::new(), Vec::new());
    for (row, owner) in all.into_iter().take(PAGE) {
        match owner {
            None => yours.push(shown(rows, row, day)?),
            Some(owner) => offered.push(Offered {
                share: row.id,
                subject: row.subject.to_string(),
                owner,
            }),
        }
    }
    Ok(ShareListAnswer::Shares {
        yours,
        offered,
        more,
    })
}

/// Who used one of `athanor`'s shares on `day`, and how often.
fn uses(
    rows: &Rows<'_, '_>,
    athanor: AthanorId,
    share: ShareId,
    day: u64,
) -> Result<ShareListAnswer, Refusal> {
    let share = own(rows, athanor, share)?.id;
    let uses = rows.share_uses(share, day)?.into_iter().take(MOST_USERS);
    let uses = uses.map(|used| ShareListUsesUsesItem {
        person: used.person,
        count: used.uses,
    });
    Ok(ShareListAnswer::Uses {
        share,
        uses: uses.collect(),
    })
}

/// Makes the share a call asks for, once everything that could refuse it
/// has: its signature is used up in the commit that makes it.
fn create(
    core: &Core,
    tx: &arca::WriteTx<'_>,
    call: &Admitted<ShareCreate>,
    drawn: [u8; 10],
) -> Result<ShareId, Refusal> {
    let grant = call.enter(tx)?;
    let (rows, args, now) = (core.rows_mut(tx), call.args(), tx.now().0);
    let subject = shares::subject(core, tx, &grant, &args.subject)?;
    let audience = audience_of(&args.audience);
    shares::may_share_with(&rows, call.person(), audience)?;
    drop(call.consume_confirmation(tx)?);
    let caps = args.caps.as_ref();
    let row = ShareRow {
        id: ShareId::mint(now, drawn),
        athanor: grant.athanor(),
        subject,
        audience,
        cap_each: caps.and_then(|caps| caps.each_person),
        cap_all: caps.and_then(|caps| caps.everyone),
        live: true,
        made_at: now,
    };
    rows.add_share(&row)?;
    rows.signal(shares::SHARES);
    Ok(row.id)
}

impl ShareHandlers for Sanctum {
    fn create(
        &self,
        call: Admitted<ShareCreate>,
    ) -> BoxFuture<'_, Result<ShareCreateAnswer, Refusal>> {
        Box::pin(async move {
            let (core, drawn) = (self.core.clone(), drawn(call.key())?);
            let made = self
                .core
                .store
                .write(Lane::Normal, move |tx| create(&core, tx, &call, drawn));
            Ok(ShareCreateAnswer::Shared { share: made.await? })
        })
    }

    fn create_repeat(
        &self,
        call: Repeat<ShareCreate>,
    ) -> BoxFuture<'_, Result<ShareCreateAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.read(move |tx| {
            let share = match call.read(tx)?.scope() {
                ScopeId::Athanor(athanor) => made(&core.rows(tx), athanor, call.key())?,
                ScopeId::Shared(_) => None,
            };
            let share = share.ok_or(Repeat::<ShareCreate>::unanswerable())?;
            Ok(ShareCreateAnswer::Shared { share })
        }))
    }

    fn audience(
        &self,
        call: Admitted<ShareAudience>,
    ) -> BoxFuture<'_, Result<ShareAudienceAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.write(Lane::Normal, move |tx| {
            let grant = call.enter(tx)?;
            let (rows, share) = (core.rows_mut(tx), call.args().share);
            let row = own(&rows, grant.athanor(), share)?;
            if !row.live {
                return Err(ENDED);
            }
            let audience = audience_of(&call.args().audience);
            shares::may_share_with(&rows, call.person(), audience)?;
            // Everything that could refuse the change has. The signature is
            // used up in the commit that makes it.
            drop(call.consume_confirmation(tx)?);
            shares::share_with(&rows, row, audience)?;
            Ok(ShareAudienceAnswer::Shared { share })
        }))
    }

    fn audience_repeat(
        &self,
        call: Repeat<ShareAudience>,
    ) -> BoxFuture<'_, Result<ShareAudienceAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.read(move |tx| {
            let (scope, share) = (call.read(tx)?.scope(), call.args().share);
            let row = core.rows(tx).share(share)?;
            match row.filter(|row| ScopeId::Athanor(row.athanor) == scope) {
                Some(_) => Ok(ShareAudienceAnswer::Shared { share }),
                None => Err(Repeat::<ShareAudience>::unanswerable()),
            }
        }))
    }

    fn revoke(
        &self,
        call: Admitted<ShareRevoke>,
    ) -> BoxFuture<'_, Result<ShareRevokeAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.write(Lane::Control, move |tx| {
            let grant = call.enter(tx)?;
            let (rows, share) = (core.rows_mut(tx), call.args().share);
            let row = own(&rows, grant.athanor(), share)?;
            if row.live {
                shares::end(&rows, row)?;
            }
            Ok(ShareRevokeAnswer::Revoked { share })
        }))
    }

    fn list(&self, call: Admitted<ShareList>) -> BoxFuture<'_, Result<ShareListAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.read(move |tx| {
            let athanor = call.enter(tx)?.athanor();
            let (rows, args) = (core.rows(tx), call.args());
            let today = shares::day(tx.now().0);
            match args.share {
                Some(share) => uses(&rows, athanor, share, today),
                None => {
                    let of = (call.person(), athanor);
                    page(&rows, Belief::of(&core, tx), of, args.after, today)
                }
            }
        }))
    }
}
