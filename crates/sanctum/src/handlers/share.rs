// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Shares: what one person lets others use.

use arca::{Lane, ScopedRead as _};
use prima::confirm::Detail;
use prima::dest::Destination;
use prima::digest::Digest;
use prima::task::BoxFuture;
use prima::teller::CredentialKind;
use prima::{
    AthanorId, Class, EntryId, OpDecl, OpName, Operation as _, PersonId, Reason, Refusal, ScopeId,
    ShareId, SharedThreadId, Stage,
};

use super::read;
use crate::called;
use crate::cards::{Also, Arguments, Called, Says};
use crate::deck::{self, Stands};
use crate::gate::{CallKey, Found};
use crate::ops::share::{
    Audience as Named, AudienceEveryone, Caps, Offered, OfferedKind, Share, ShareAudienceArgs,
    ShareCreateArgs, ShareListUsesUsesItem, ShareState,
};
use crate::ops::{
    ShareAudience, ShareAudienceAnswer, ShareCreate, ShareCreateAnswer, ShareHandlers, ShareList,
    ShareListAnswer, ShareRevoke, ShareRevokeAnswer,
};
use crate::people::Belief;
use crate::rows::{Audience, EntryRow, Kept, ShareRow, ThreadKind};
use crate::shares::{self, NOT_SHARED};
use crate::tables::Rows;
use crate::{Admitted, Core, Repeat, Sanctum, entropy};

/// How many shares one page holds, those a person made and those others
/// made together: as many as one frame carries with all the hosts each may
/// name.
const PAGE: usize = 32;
/// The most people one answer says the uses of.
const MOST_USERS: usize = 1_000;

const ENDED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("share_ended"),
    "This is no longer shared. Share it again instead.",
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
    /// How often it may be used, as far as the call says it.
    caps: Option<&'a Caps>,
}

impl Lending<'_> {
    /// What the confirmation of it calls what was asked for, and what it says
    /// beside that: whom it was with, how often it may be used, and where it
    /// goes. It holds for all of that, as its person reads it, and for what is
    /// lent as they named, entered and narrowed it, at the revision of its
    /// share, for everybody who sits in a thread it is or was lent to, named or
    /// not, since they sit there themselves, and for one person as they were let
    /// in. Fails for what is lent to
    /// nobody however it is signed.
    fn shown(
        &self,
        rows: &Rows<'_, '_>,
        (person, athanor): (PersonId, AthanorId),
    ) -> Result<(Called, Stands), Refusal> {
        let row = shares::may_share(rows, athanor, self.entry)?;
        shares::may_share_with(rows, person, self.audience)?;
        let (mut seat, mut is_group) = (None, false);
        if let Audience::Thread(thread) = self.audience {
            seat = rows.seat(thread, person)?;
            is_group = rows
                .thread(thread)?
                .is_some_and(|row| row.kind == ThreadKind::Group);
        }
        // Whoever went and came back since is let in at another revision.
        let known = match self.audience {
            Audience::Person(person) => rows.person(person)?.map(|row| row.rev),
            Audience::Thread(_) | Audience::Everyone => None,
        };
        let (revision, since) = (self.by.map(|it| it.revision), seat.map(|it| it.since));
        let what = called::credential(rows, &row)?;
        let with = whom(rows, self.audience, person)?;
        let limits = match self.by {
            Some(share) => limits(share.cap_each, share.cap_all),
            None => {
                let caps = |of: fn(&Caps) -> Option<u64>| self.caps.and_then(of);
                limits(caps(|it| it.each_person), caps(|it| it.everyone))
            }
        };
        let mut said = Vec::new();
        if let Some(share) = self.by {
            let before = whom(rows, share.audience, person)?;
            said.push(Also::says(UNTIL_NOW, "Shared until now with", before));
        }
        if self.caps.is_none() {
            said.push(Also::says("caps", "Uses a day", &*limits));
        }
        if is_group || matches!(self.audience, Audience::Everyone) {
            said.push(Also::says("joins", "People who join later", JOINS));
        }
        said.extend(goes(&row.destination));
        let [now, before] = [Some(self.audience), self.by.map(|it| it.audience)].map(|of| {
            Ok::<_, Refusal>(match of {
                Some(Audience::Thread(thread)) => Some(sits(rows, thread)?),
                _ => None,
            })
        });
        let kept = (deck::bound(&row)?, &row.name, revision, since, known);
        let stands = Stands::of(said, &(kept, &what, &with, now?, before?))?;
        let lent = if self.by.is_some() {
            "share"
        } else {
            "subject"
        };
        let called = [(lent, what), (AUDIENCE, with), ("caps", limits)];
        let called = called.map(|(arg, words)| (arg, Says::Name(words)));
        Ok((called.into(), stands))
    }
}

/// The title of `thread`, whole, and everybody who sits there, by their ids and
/// in the order of them.
fn sits(rows: &Rows<'_, '_>, thread: SharedThreadId) -> Kept<(Option<String>, Vec<PersonId>)> {
    let title = rows.thread(thread)?.map(|row| row.title);
    let seats = rows.seats(thread)?.into_iter();
    Ok((title, seats.map(|seat| seat.person).collect()))
}

/// What a confirmation names whom something is shared with by, and whom it was.
const AUDIENCE: &str = "audience";
const UNTIL_NOW: &str = "until_now";
const JOINS: &str = "Can use it too, and see the same about it";

/// Whether the detail `name` of a confirmation of `operation` says whom
/// something is shared with.
pub(crate) fn says_whom(operation: &OpName, name: &str) -> bool {
    [ShareCreate::NAME, ShareAudience::NAME].contains(operation)
        && [AUDIENCE, UNTIL_NOW].contains(&name)
}

/// How often what is lent may be used in a day, by `each` person and by `all`
/// of them.
fn limits(each: Option<u64>, all: Option<u64>) -> String {
    let most = |most: Option<u64>| most.map_or("no limit".to_owned(), |most| most.to_string());
    match (each, all) {
        (None, None) => "No limit".to_owned(),
        (None, Some(all)) => format!("{all} in total, with no limit for each person"),
        (Some(each), _) => format!("{each} for each person, {} in total", most(all)),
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
    let paths = to.paths.iter().map(ToString::to_string);
    [
        list("hosts", "Sent to", hosts.collect()),
        list("methods", "Request methods", methods.collect()),
        list("paths", "Paths, and everything below them", paths.collect()),
    ]
}

/// What a confirmation of `decl` calls and says of the credential that is lent
/// by it (`Lending::shown`). Any other operation shows nothing of this.
pub(crate) fn lending(
    rows: &Rows<'_, '_>,
    found: &Found,
    decl: &OpDecl,
    asked: Arguments<'_>,
) -> Result<(Called, Stands), Refusal> {
    let whose = (found.person, found.athanor);
    let shown = if decl.name == ShareCreate::NAME {
        let args: ShareCreateArgs = read(asked)?;
        let lent = Lending {
            entry: args.subject,
            by: None,
            audience: audience_of(&args.audience),
            caps: args.caps.as_ref(),
        };
        lent.shown(rows, whose)
    } else if decl.name == ShareAudience::NAME {
        let args: ShareAudienceArgs = read(asked)?;
        going(rows, found.athanor, args.share).and_then(|row| {
            let lent = Lending {
                entry: row.entry,
                by: Some(&row),
                audience: audience_of(&args.audience),
                caps: None,
            };
            lent.shown(rows, whose)
        })
    } else {
        return Ok(Default::default());
    };
    shown.map_err(|why| why.at(Stage::Fresh))
}

/// Whom `audience` is, as its owner `whose` reads it.
fn whom(rows: &Rows<'_, '_>, audience: Audience, whose: PersonId) -> Kept<String> {
    match audience {
        Audience::Person(person) => called::person(rows, person, whose),
        Audience::Thread(thread) => called::thread(rows, thread, whose),
        Audience::Everyone => Ok("Everyone on this CYFR".to_owned()),
    }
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

/// What whoever uses `share` reads of the credential `entry` of `owner`: what
/// the card its owner signed says they read, and no more.
fn lent(share: ShareId, entry: EntryRow, owner: PersonId) -> Result<Offered, Refusal> {
    let kind = match entry.kind {
        CredentialKind::ApiKey => OfferedKind::ApiKey,
        CredentialKind::Bundle
        | CredentialKind::Oauth
        | CredentialKind::OauthClient
        | CredentialKind::Registry
        | CredentialKind::Chat
        | CredentialKind::Signing => return Err(NOT_SHARED),
    };
    let hosts = entry.destination.hosts.iter();
    Ok(Offered {
        share,
        name: entry.name,
        kind,
        hosts: hosts.map(ToString::to_string).collect(),
        owner,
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
            Some(owner) => {
                let entry = rows.entry(row.entry)?.ok_or(NOT_SHARED)?;
                offered.push(lent(row.id, entry, owner)?);
            }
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
        caps: args.caps.as_ref(),
    };
    let (_, shown) = lent.shown(&rows, (call.person(), grant.athanor()))?;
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
                caps: None,
            };
            let (_, shown) = lent.shown(&rows, (call.person(), grant.athanor()))?;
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
