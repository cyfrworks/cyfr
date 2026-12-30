// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Shares: what one person lets others use.

use arca::{Lane, ScopedRead as _};
use prima::confirm::Detail;
use prima::dest::Destination;
use prima::digest::Digest;
use prima::task::BoxFuture;
use prima::{
    AthanorId, Class, EntryId, OpDecl, Operation as _, PersonId, Reason, Refusal, ScopeId, ShareId,
    Stage,
};

use super::read;
use crate::called;
use crate::cards::{Also, Arguments, Called, Says};
use crate::deck::{self, Stands, inert};
use crate::gate::{CallKey, Found};
use crate::ops::share::{
    Audience as Named, AudienceEveryone, Caps, Offered, Share, ShareAudienceArgs, ShareCreateArgs,
    ShareListUsesUsesItem, ShareState,
};
use crate::ops::{
    ShareAudience, ShareAudienceAnswer, ShareCreate, ShareCreateAnswer, ShareHandlers, ShareList,
    ShareListAnswer, ShareRevoke, ShareRevokeAnswer,
};
use crate::people::Belief;
use crate::rows::{Audience, EntryRow, Kept, ShareRow};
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

/// `share` of `athanor`, whose audience is to change. One that ended is with
/// nobody again.
fn going(rows: &Rows<'_, '_>, athanor: AthanorId, share: ShareId) -> Result<ShareRow, Refusal> {
    let row = own(rows, athanor, share)?;
    if row.live { Ok(row) } else { Err(ENDED) }
}

/// What is lent, and whom to, as its owner is asked to sign for it.
struct Lending<'a> {
    entry: EntryId,
    /// The share it is lent by already, where it is one's audience that
    /// changes.
    by: Option<&'a ShareRow>,
    audience: Audience,
}

impl Lending<'_> {
    /// What the confirmation of it says beside what was asked for: where that
    /// goes. What is lent stands as its person named, entered and narrowed it,
    /// at the revision of its share, and since they sit in the thread it is
    /// lent to. Fails for what is lent to nobody however it is signed.
    fn shown(
        &self,
        rows: &Rows<'_, '_>,
        (person, athanor): (PersonId, AthanorId),
    ) -> Result<Stands, Refusal> {
        let row = shares::may_share(rows, athanor, self.entry)?;
        shares::may_share_with(rows, person, self.audience)?;
        let seat = match self.audience {
            Audience::Thread(thread) => rows.seat(thread, person)?,
            Audience::Person(_) | Audience::Everyone => None,
        };
        let (revision, since) = (self.by.map(|it| it.revision), seat.map(|it| it.since));
        let shown = goes(&row.destination).into();
        Stands::of(shown, &(deck::bound(&row)?, &row.name, revision, since))
    }
}

/// Where what is lent is sent, and with which requests.
fn goes(to: &Destination) -> [Also; 3] {
    let list = |name, label, items: Vec<String>| Also {
        name,
        label,
        value: Detail::List(items),
    };
    let scheme = to.scheme.word();
    let hosts = to.hosts.iter();
    let hosts = hosts.map(|host| format!("{scheme}://{host}:{}", to.port));
    let methods = to.methods.iter().map(|method| method.word().to_owned());
    let paths = to.paths.iter().map(|path| inert(&path.to_string()));
    [
        list("hosts", "Sent to", hosts.collect()),
        list("methods", "With the methods", methods.collect()),
        list("paths", "Under the paths", paths.collect()),
    ]
}

/// What a confirmation of `decl` shows of the credential that is lent by it
/// (`Lending::shown`). Any other operation shows nothing of this.
pub(crate) fn lending(
    rows: &Rows<'_, '_>,
    found: &Found,
    decl: &OpDecl,
    asked: Arguments<'_>,
) -> Result<Stands, Refusal> {
    let whose = (found.person, found.athanor);
    let shown = if decl.name == ShareCreate::NAME {
        let args: ShareCreateArgs = read(asked)?;
        let lent = Lending {
            entry: args.subject,
            by: None,
            audience: audience_of(&args.audience),
        };
        lent.shown(rows, whose)
    } else if decl.name == ShareAudience::NAME {
        let args: ShareAudienceArgs = read(asked)?;
        going(rows, found.athanor, args.share).and_then(|row| {
            let lent = Lending {
                entry: row.entry,
                by: Some(&row),
                audience: audience_of(&args.audience),
            };
            lent.shown(rows, whose)
        })
    } else {
        return Ok(Stands::default());
    };
    shown.map_err(|why| why.at(Stage::Fresh))
}

/// Whom `audience` is, as its owner `whose` reads it.
fn whom(rows: &Rows<'_, '_>, audience: Audience, whose: PersonId) -> Kept<String> {
    match audience {
        Audience::Person(person) => called::person(rows, person, whose),
        Audience::Thread(thread) => called::thread(rows, thread, whose),
        Audience::Everyone => Ok("Everyone in this CYFR".to_owned()),
    }
}

/// What a call of `decl` lends and whom to, each by what it is called to its
/// owner, and whom a share was with until now. Who sits in a thread and what
/// anybody is called may be otherwise as it is signed for, and it holds all the
/// same: it is with whoever sits there at each use.
pub(crate) fn names(
    rows: &Rows<'_, '_>,
    found: &Found,
    decl: &OpDecl,
    asked: Arguments<'_>,
) -> Result<(Called, Option<Also>), Refusal> {
    let (entry, by, audience) = if decl.name == ShareCreate::NAME {
        let args: ShareCreateArgs = read(asked)?;
        (args.subject, None, args.audience)
    } else if decl.name == ShareAudience::NAME {
        let args: ShareAudienceArgs = read(asked)?;
        let row = own(rows, found.athanor, args.share)?;
        (row.entry, Some(row.audience), args.audience)
    } else {
        return Ok((Called::new(), None));
    };
    let own = |row: &EntryRow| row.athanor == found.athanor;
    let entry = rows.entry(entry)?.filter(own).ok_or(NOT_SHARED)?;
    let what = if by.is_some() { "share" } else { "subject" };
    let whose = found.person;
    let named = Called::from([
        (what, called::credential(rows, &entry)?),
        (
            "audience",
            Says::Name(whom(rows, audience_of(&audience), whose)?),
        ),
    ]);
    let until = by.map(|before| whom(rows, before, whose)).transpose()?;
    let until = until.map(|before| Also::says("until_now", "Shared until now with", before));
    Ok((named, until))
}

/// A share as its owner is shown it.
fn shown(rows: &Rows<'_, '_>, row: ShareRow, day: u64) -> Result<Share, Refusal> {
    let today = rows.share_uses(row.id, day)?;
    Ok(Share {
        share: row.id,
        subject: row.entry,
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
                name: rows.entry(row.entry)?.ok_or(NOT_SHARED)?.name,
                share: row.id,
                subject: row.entry,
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
/// has: its signature is used up in the commit that makes it, and is good for
/// what its person was shown and nothing else.
fn create(
    core: &Core,
    tx: &arca::WriteTx<'_>,
    call: &Admitted<ShareCreate>,
    drawn: [u8; 10],
) -> Result<ShareId, Refusal> {
    let grant = call.enter(tx)?;
    let (rows, args, now) = (core.rows_mut(tx), call.args(), tx.now().0);
    let audience = audience_of(&args.audience);
    let lent = Lending {
        entry: args.subject,
        by: None,
        audience,
    };
    let shown = lent.shown(&rows, (call.person(), grant.athanor()))?;
    call.consume_confirmation(tx)?.holds_for(&shown)?;
    let caps = args.caps.as_ref();
    let row = ShareRow {
        id: ShareId::mint(now, drawn),
        athanor: grant.athanor(),
        entry: args.subject,
        audience,
        cap_each: caps.and_then(|caps| caps.each_person),
        cap_all: caps.and_then(|caps| caps.everyone),
        live: true,
        made_at: now,
        revision: 1,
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
            let row = going(&rows, grant.athanor(), share)?;
            let audience = audience_of(&call.args().audience);
            let lent = Lending {
                entry: row.entry,
                by: Some(&row),
                audience,
            };
            let shown = lent.shown(&rows, (call.person(), grant.athanor()))?;
            // Everything that could refuse the change has. The signature is
            // used up in the commit that makes it, and is good for what its
            // person was shown and nothing else.
            call.consume_confirmation(tx)?.holds_for(&shown)?;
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
